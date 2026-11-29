#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS minigbm: %s\n' "$*" >&2; exit 1; }

[[ $# == 4 && -d $1 && -d $2 && -d $3 && ! -e $4 && ! -L $4 ]] ||
    fail "usage: ${0##*/} AOSP_INPUTS ANDROID_PLATFORM_INPUTS NDK_ROOT NEW_VENDOR"
inputs=$(realpath -e -- "$1")
platform=$(realpath -e -- "$2")
ndk=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
llvm=$ndk/toolchains/llvm/prebuilt/linux-x86_64
sysroot=$llvm/sysroot
api_libs=$sysroot/usr/lib/aarch64-linux-android/37
builtins=$llvm/lib/clang/21/lib/linux/libclang_rt.builtins-aarch64-android.a
target=(--target=aarch64-linux-android37 "--sysroot=$sysroot")

work=$(mktemp -d -- "${output%/*}/.gbos-minigbm.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
src=$work/minigbm
headers=$work/headers
vendor=$work/vendor
mkdir -p -- "$src" "$headers" "$vendor/lib64/hw" "$work"/{api,cpp,generated,objects}
tar -xzf "$inputs/minigbm.tar.gz" -C "$src"
tar -xzf "$platform/clang-libcxx-headers.tar.gz" -C "$work/cpp"
[[ -L $work/cpp/__config_site ]] || fail 'unexpected platform libc++ layout'
unlink -- "$work/cpp/__config_site"
install -m644 -- "$platform/platform-config-site" "$work/cpp/__config_site"
grep -Fxq '#define _LIBCPP_ABI_NAMESPACE __1' "$work/cpp/__config_site" ||
    fail 'expected Android platform libc++ ABI namespace'

includes=()
for archive in "$inputs/headers/"*.tar.gz "$platform/"binder-*.tar.gz; do
    group=${archive##*/}
    directory=$headers/${group%.tar.gz}
    mkdir -- "$directory"
    tar -xzf "$archive" -C "$directory"
    includes+=(-isystem "$directory")
done
includes+=(-isystem "$headers/libdrm/include/drm")

mkdir -p -- "$work/api/"{common2,graphics7}
tar -xzf "$platform/common2.tar.gz" -C "$work/api/common2"
tar -xzf "$platform/graphics7.tar.gz" -C "$work/api/graphics7"
[[ $(tail -n 1 "$work/api/graphics7/.hash") == 83e58c8276ecf8c32a567b3830cd4d1c0b43bfdb ]] ||
    fail 'unexpected frozen Graphics Common interface'
find "$work/api/graphics7" -type f -name '*.aidl' -print0 | sort -z > "$work/aidl-files"
mapfile -d '' -t aidl_files < "$work/aidl-files"
(( ${#aidl_files[@]} > 0 )) || fail 'missing Graphics Common AIDL sources'
LD_LIBRARY_PATH="$platform/aidl-host" "$platform/aidl-host/aidl" \
    --lang=ndk --structured --stability=vintf --min_sdk_version=29 --omit_invocation \
    --version=7 --hash=83e58c8276ecf8c32a567b3830cd4d1c0b43bfdb \
    "-I$work/api/common2" "-I$work/api/graphics7" \
    "-h$work/generated" "-o$work/generated" "${aidl_files[@]}"

# AOSP libdrm exports its core interface list. Use it for the cross link;
# the fitted vendor supplies the real libdrm and its kernel ioctls.
awk 'BEGIN { print ".text" }
     /^[A-Za-z_][A-Za-z0-9_]*$/ {
         printf ".global %s\n.type %s, %%function\n%s: ret\n", $0, $0, $0
     }' "$headers/libdrm/core-symbols.txt" > "$work/libdrm-link.S"
clang "${target[@]}" -fuse-ld=lld -nostdlib -shared -Wl,-soname,libdrm.so \
    "$work/libdrm-link.S" -o "$work/libdrm.so"

flags=("${target[@]}" "${includes[@]}" -O2 -DNDEBUG -fPIC -fstack-protector-strong
    -ffunction-sections -fdata-sections "-ffile-prefix-map=$work=."
    -DANDROID_API_LEVEL=37 -D_FILE_OFFSET_BITS=64 -D_GNU_SOURCE=1
    -DDRV_MSM -DHAS_DMABUF_SYSTEM_HEAP -DQCOM_DISABLE_COMPRESSED_NV12)
cpp_flags=("${flags[@]}" -std=c++20 -nostdinc++ -isystem "$work/cpp" -I"$work/generated")
objects=()
# Match external/minigbm's core and gralloc-common filegroups.
for source in amdgpu backend_mock dma_heap drv drv_array_helpers drv_helpers dumb_driver \
    i915 mediatek msm rockchip vc4 virtgpu virtgpu_cross_domain virtgpu_virgl xe; do
    object=$work/objects/$source.o
    clang "${flags[@]}" -std=gnu17 -c "$src/$source.c" -o "$object"
    objects+=("$object")
done
for source in cros_gralloc_buffer cros_gralloc_driver cros_gralloc_helpers; do
    object=$work/objects/$source.o
    clang++ "${cpp_flags[@]}" -c "$src/cros_gralloc/$source.cc" -o "$object"
    objects+=("$object")
done
clang++ "${cpp_flags[@]}" -c "$src/cros_gralloc/gralloc0/gralloc0.cc" -o "$work/objects/gralloc0.o"

link=("${target[@]}" -fuse-ld=lld -nostdlib -shared
    -Wl,--no-undefined,--as-needed,--build-id=sha1,--strip-debug,-z,relro,-z,now,-z,max-page-size=16384)
runtime=("$platform/target/libc++.so" "$api_libs/libc.so" "$api_libs/libm.so" "$api_libs/libdl.so" "$builtins")
# Match the DMA-BUF heap provider's Android 17 C++ ABI. The fitted
# vendor library is used at runtime.
clang++ "${cpp_flags[@]}" -c "$inputs/BufferAllocator.cpp" -o "$work/objects/BufferAllocator.o"
clang++ "${link[@]}" -Wl,-soname,libdmabufheap.so "$api_libs/crtbegin_so.o" "$work/objects/BufferAllocator.o" \
    "$inputs/target/"lib{base,log}.so "${runtime[@]}" "$api_libs/crtend_so.o" -o "$work/libdmabufheap.so"
core=$vendor/lib64/libminigbm_gralloc.so
gralloc=$vendor/lib64/hw/gralloc.minigbm.so
clang++ "${link[@]}" -Wl,-soname,libminigbm_gralloc.so "$api_libs/crtbegin_so.o" "${objects[@]}" \
    "$work/libdrm.so" "$work/libdmabufheap.so" "$inputs/target/"lib{cutils,gralloctypes,nativewindow,log,sync}.so \
    "${runtime[@]}" "$api_libs/crtend_so.o" -o "$core"
clang++ "${link[@]}" -Wl,-soname,gralloc.minigbm.so "$api_libs/crtbegin_so.o" "$work/objects/gralloc0.o" \
    "$core" "$work/libdmabufheap.so" "$inputs/target/"lib{cutils,gralloctypes,nativewindow,log,sync}.so \
    "${runtime[@]}" "$api_libs/crtend_so.o" -o "$gralloc"

for library in "$core" "$gralloc"; do
    readelf -h -n -d --wide "$library" > "$work/elf"
    readelf --dyn-syms --wide "$library" > "$work/symbols"
    grep -Eq '^  Machine: +AArch64$' "$work/elf" &&
        grep -Eq '^  Android[[:space:]]' "$work/elf" &&
        ! grep -Eq 'GLIBC_|__ndk1|\(RPATH\)|\(RUNPATH\)' "$work/elf" "$work/symbols" ||
        fail "unexpected Android ELF at ${library##*/}"
    awk -F'[][]' '/\(NEEDED\)/ { print $2 }' "$work/elf" > "$vendor/${library##*/}.needed"
done
strings -a "$core" > "$work/core-strings"
grep -Fxq 'DRM_IOCTL_MSM_GEM_NEW failed with %s' "$work/core-strings" || fail 'missing MSM backend'
grep -Fxq libdrm.so "$vendor/libminigbm_gralloc.so.needed" || fail 'missing libdrm import'
grep -Fxq libminigbm_gralloc.so "$vendor/gralloc.minigbm.so.needed" || fail 'missing shared gralloc import'
awk '$4 == "OBJECT" && $5 == "GLOBAL" && $6 == "DEFAULT" && $7 ~ /^[0-9]+$/ && $8 == "HMI" { found = 1 }
     END { exit !found }' "$work/symbols" || fail 'missing legacy gralloc HMI'
(cd -- "$vendor" && sha256sum -- lib64/libminigbm_gralloc.so lib64/hw/gralloc.minigbm.so > SHA256SUMS)
install -m644 -- "$src/LICENSE" "$vendor/MINIGBM-LICENSE"
mv -nT -- "$vendor" "$output"
[[ ! -d $vendor ]] || fail 'output appeared during build'

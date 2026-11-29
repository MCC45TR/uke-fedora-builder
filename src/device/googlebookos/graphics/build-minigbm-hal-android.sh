#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS minigbm HAL: %s\n' "$*" >&2; exit 1; }

[[ $# == 6 && -d $1 && -d $2 && -d $3 && -d $4 && -d $5 && ! -e $6 && ! -L $6 ]] ||
    fail "usage: ${0##*/} HAL_INPUTS MINIGBM_INPUTS PLATFORM_INPUTS LINK_INPUTS NDK_ROOT NEW_VENDOR"
hal=$(realpath -e -- "$1")
minigbm=$(realpath -e -- "$2")
platform=$(realpath -e -- "$3")
link_inputs=$(realpath -e -- "$4")
ndk=$(realpath -e -- "$5")
output=$(realpath -m -- "$6")
llvm=$ndk/toolchains/llvm/prebuilt/linux-x86_64
sysroot=$llvm/sysroot
api_libs=$sysroot/usr/lib/aarch64-linux-android/37
builtins=$llvm/lib/clang/21/lib/linux/libclang_rt.builtins-aarch64-android.a
target=(--target=aarch64-linux-android37 "--sysroot=$sysroot")

work=$(mktemp -d -- "${output%/*}/.gbos-minigbm-hal.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
src=$work/minigbm
headers=$work/headers
vendor=$work/vendor
mkdir -p -- "$src" "$headers" "$vendor/bin/hw" "$vendor/lib64/hw" "$work"/{api,cpp,generated,objects}
tar -xzf "$minigbm/minigbm.tar.gz" -C "$src"
tar -xzf "$platform/clang-libcxx-headers.tar.gz" -C "$work/cpp"
[[ -L $work/cpp/__config_site ]] || fail 'unexpected platform libc++ layout'
unlink -- "$work/cpp/__config_site"
install -m644 -- "$platform/platform-config-site" "$work/cpp/__config_site"
grep -Fxq '#define _LIBCPP_ABI_NAMESPACE __1' "$work/cpp/__config_site" ||
    fail 'expected Android platform libc++ ABI namespace'

includes=()
for archive in "$minigbm/headers/"*.tar.gz "$hal/headers/"*.tar.gz "$platform/"binder-*.tar.gz; do
    group=${archive##*/}
    directory=$headers/${group%.tar.gz}
    mkdir -- "$directory"
    tar -xzf "$archive" -C "$directory"
    includes+=(-isystem "$directory")
done
includes+=(-isystem "$headers/libdrm/include/drm" -isystem "$headers/aidl-support/include"
    -isystem "$headers/mapper-utils/include")
while IFS= read -r directory; do
    includes+=(-isystem "$directory")
done < <(find "$headers"/{vndk-graphics,vndk-hidl,vndk-hidl-generated} -type d \( -name gen -o -name include \) | sort)

generate_aidl_headers() {
    local name=$1 version=$2 hash=$3 source=$4
    local api=$work/api/$name generated=$work/generated/$name
    local -a aidl_files
    mkdir -p -- "$api" "$generated"
    tar -xzf "$source" -C "$api"
    [[ $(tail -n 1 "$api/.hash") == "$hash" ]] || fail "unexpected frozen $name interface hash"
    find "$api" -type f -name '*.aidl' -print0 | sort -z > "$work/aidl-files"
    mapfile -d '' -t aidl_files < "$work/aidl-files"
    (( ${#aidl_files[@]} > 0 )) || fail "missing $name AIDL sources"
    LD_LIBRARY_PATH="$platform/aidl-host" "$platform/aidl-host/aidl" \
        --lang=ndk --structured --stability=vintf --min_sdk_version=29 --omit_invocation \
        "--version=$version" "--hash=$hash" "-I$api" "${aidl_imports[@]}" \
        "-h$generated" "-o$generated" "${aidl_files[@]}"
}

aidl_imports=()
generate_aidl_headers common2 2 c32ddfdeb69c6e4a8a45519e6f9a39c4b66fd99f "$platform/common2.tar.gz"
aidl_imports+=("-I$work/api/common2")
generate_aidl_headers graphics7 7 83e58c8276ecf8c32a567b3830cd4d1c0b43bfdb "$platform/graphics7.tar.gz"
aidl_imports+=("-I$work/api/graphics7")
generate_aidl_headers allocator2 2 9499fec09c544e9de5be3c87125721600f8ade66 "$hal/allocator2.tar.gz"
generate_aidl_headers allocator3 3 b061131f0ee5260aa8f779bf3569dfc861a1b89c "$platform/allocator3.tar.gz"

flags=("${target[@]}" "${includes[@]}" -I"$src" -I"$work/generated/common2" -I"$work/generated/graphics7"
    -std=c++20 -fno-rtti -nostdinc++ -isystem "$work/cpp" -O2 -DNDEBUG -fPIC -fstack-protector-strong
    -ffunction-sections -fdata-sections "-ffile-prefix-map=$work=."
    -DANDROID_API_LEVEL=37 -D_FILE_OFFSET_BITS=64 -D_GNU_SOURCE=1
    -DDRV_MSM -DHAS_DMABUF_SYSTEM_HEAP -DQCOM_DISABLE_COMPRESSED_NV12)
objects=$work/objects
gralloc=$src/cros_gralloc
clang++ "${flags[@]}" -c "$gralloc/gralloc4/CrosGralloc4Utils.cc" -o "$objects/utils.o"
clang++ "${flags[@]}" -c "$gralloc/gralloc4/CrosGralloc4Mapper.cc" -o "$objects/mapper4.o"
clang++ "${flags[@]}" -I"$work/generated/allocator2" -c "$gralloc/mapper_stablec/Mapper.cpp" -o "$objects/mapper5.o"
for source in Allocator Main; do
    clang++ "${flags[@]}" -I"$work/generated/allocator3" -c "$gralloc/aidl/$source.cpp" -o "$objects/$source.o"
done
clang++ "${flags[@]}" -c "$headers/aidl-support/NativeHandle.cpp" -o "$objects/NativeHandle.o"

core=$link_inputs/usr/share/uke-gbos-minigbm-android/lib64/libminigbm_gralloc.so
allocator_v3=$link_inputs/usr/share/uke-gbos-allocator-aidl-android/android.hardware.graphics.allocator-V3-ndk.so
[[ -s $core && -s $allocator_v3 ]] || fail 'missing signed minigbm or allocator interface import'
common=("${target[@]}" -fuse-ld=lld -nostdlib
    -Wl,--no-undefined,--allow-shlib-undefined,--as-needed,--build-id=sha1,--strip-debug,-z,relro,-z,now,-z,max-page-size=16384)
libs=("$core" "$hal/target/android.hardware.graphics.mapper@4.0.so" "$hal/target/"lib{hidlbase,utils}.so
    "$minigbm/target/"lib{base,gralloctypes,log,cutils,sync}.so
    "$platform/target/libbinder_ndk.so" "$platform/target/libc++.so"
    "$api_libs/libc.so" "$api_libs/libm.so" "$api_libs/libdl.so" "$builtins")
utils=libminigbm_gralloc4_utils.so
mapper=mapper.minigbm.so
allocator=android.hardware.graphics.allocator-service.minigbm
clang++ "${common[@]}" -shared "-Wl,-soname,$utils" "$api_libs/crtbegin_so.o" "$objects/utils.o" \
    "${libs[@]}" "$api_libs/crtend_so.o" -o "$vendor/lib64/$utils"
clang++ "${common[@]}" -shared "-Wl,-soname,$mapper" "$api_libs/crtbegin_so.o" \
    "$objects/"{mapper5,mapper4,utils}.o "${libs[@]}" "$api_libs/crtend_so.o" -o "$vendor/lib64/hw/$mapper"
clang++ "${common[@]}" -pie -Wl,-dynamic-linker,/system/bin/linker64 "$api_libs/crtbegin_dynamic.o" \
    "$objects/"{Main,Allocator,NativeHandle}.o "$allocator_v3" "$vendor/lib64/$utils" \
    "${libs[@]}" "$api_libs/crtend_android.o" -o "$vendor/bin/hw/$allocator"

artifacts=("lib64/$utils" "lib64/hw/$mapper" "bin/hw/$allocator")
for path in "${artifacts[@]}"; do
    library=$vendor/$path
    readelf -h -n -l -d --wide "$library" > "$work/elf"
    readelf --dyn-syms --wide "$library" > "$work/symbols"
    grep -Eq '^  Machine: +AArch64$' "$work/elf" &&
        grep -Eq '^  Android[[:space:]]' "$work/elf" &&
        ! grep -Eq 'GLIBC_|__ndk1|\(RPATH\)|\(RUNPATH\)' "$work/elf" "$work/symbols" ||
        fail "unexpected Android ELF at $path"
    awk -F'[][]' '/\(NEEDED\)/ { print $2 }' "$work/elf" > "$vendor/${path##*/}.needed"
    case $path in
        "lib64/hw/$mapper")
            awk '$5=="GLOBAL" && $6=="DEFAULT" && $7 ~ /^[0-9]+$/ {
                     if ($4=="FUNC" && $8=="AIMapper_loadIMapper") load=1
                     if ($4=="OBJECT" && $8=="ANDROID_HAL_MAPPER_VERSION") version=1
                 } END { exit !(load && version) }' "$work/symbols" ||
                fail 'missing stable Mapper exports'
            grep -Fxq libminigbm_gralloc.so "$vendor/$mapper.needed" ||
                fail 'Mapper is missing the shared MSM core'
            ! grep -Fxq "$utils" "$vendor/$mapper.needed" ||
                fail 'Mapper must keep its Gralloc4 helper code in the same-process HAL'
            ;;
        "bin/hw/$allocator")
            grep -Fq '[Requesting program interpreter: /system/bin/linker64]' "$work/elf" ||
                fail 'unexpected allocator program interpreter'
            for dep in android.hardware.graphics.allocator-V3-ndk.so libminigbm_gralloc.so "$utils"; do
                grep -Fxq "$dep" "$vendor/$allocator.needed" || fail "allocator is missing $dep"
            done
            ;;
    esac
done
(cd -- "$vendor" && sha256sum -- "${artifacts[@]}" > SHA256SUMS)
install -m644 -- "$src/LICENSE" "$vendor/MINIGBM-LICENSE"
mv -nT -- "$vendor" "$output"
[[ ! -d $vendor ]] || fail 'output appeared during build'

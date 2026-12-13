#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS DRM Composer: %s\n' "$*" >&2; exit 1; }

[[ $# == 6 && -d $1 && -d $2 && -d $3 && -d $4 && -d $5 && ! -e $6 && ! -L $6 ]] ||
    fail "usage: ${0##*/} COMPOSER_INPUTS MINIGBM_INPUTS PLATFORM_INPUTS HAL_INPUTS NDK_ROOT NEW_VENDOR"
inputs=$(realpath -e -- "$1")
minigbm=$(realpath -e -- "$2")
platform=$(realpath -e -- "$3")
hal=$(realpath -e -- "$4")
ndk=$(realpath -e -- "$5")
output=$(realpath -m -- "$6")
llvm=$ndk/toolchains/llvm/prebuilt/linux-x86_64
sysroot=$llvm/sysroot
api_libs=$sysroot/usr/lib/aarch64-linux-android/37
builtins=$llvm/lib/clang/21/lib/linux/libclang_rt.builtins-aarch64-android.a
target=(--target=aarch64-linux-android37 "--sysroot=$sysroot")

work=$(mktemp -d -- "${output%/*}/.gbos-drm-composer.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
src=$work/drm_hwcomposer
headers=$work/headers
vendor=$work/vendor
mkdir -p -- "$src" "$headers" "$vendor/bin/hw" "$vendor/lib64" \
    "$work"/{api,cpp,aidl,objects,display-info,math} "$work/ui/"{include,include_types,include_vndk}
tar -xzf "$inputs/drm_hwcomposer.tar.gz" -C "$src"
tar -xzf "$inputs/libdisplay-info.tar.gz" -C "$work/display-info"
tar -xzf "$inputs/math.tar.gz" -C "$work/math"
tar -xzf "$inputs/ui.tar.gz" -C "$work/ui/include"
tar -xzf "$inputs/ui-types.tar.gz" -C "$work/ui/include_types"
tar -xzf "$inputs/ui-vndk.tar.gz" -C "$work/ui/include_vndk"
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
includes+=(-isystem "$headers/libdrm/include/drm" -isystem "$headers/libdrm/android"
    -isystem "$headers/aidl-support/include")
while IFS= read -r directory; do
    includes+=(-isystem "$directory")
done < <(find "$headers"/{vndk-graphics,vndk-hidl,vndk-hidl-generated} -type d \( -name gen -o -name include \) | sort)

link=("${target[@]}" -fuse-ld=lld -nostdlib
    -Wl,--no-undefined,--allow-shlib-undefined,--as-needed,--build-id=sha1,--strip-debug,-z,relro,-z,now,-z,max-page-size=16384)
runtime=("$platform/target/libc++.so" "$api_libs/libc.so" "$api_libs/libm.so" "$api_libs/libdl.so" "$builtins")

# The frozen Composer interface uses the platform VINTF exports as well
# as the newer public Binder exports. The actual device provides Binder.
readelf --dyn-syms --wide "$platform/target/libbinder_ndk.so" "$api_libs/libbinder_ndk.so" |
    awk '$4=="FUNC" && $5=="GLOBAL" && $7 ~ /^[0-9]+$/ &&
         $8 ~ /^[A-Za-z_][A-Za-z0-9_]*@@LIBBINDER_NDK[0-9]*$/ {
             split($8,symbol,"@@"); print symbol[2],symbol[1]
         }' | sort -u > "$work/binder-exports"
awk 'seen[$2]++ { exit 1 } END { if (NR==0) exit 1 }' "$work/binder-exports" ||
    fail 'conflicting Binder export versions'
awk 'BEGIN { print ".text" }
     { printf ".global %s\n.type %s, %%function\n%s: ret\n", $2, $2, $2 }' \
    "$work/binder-exports" > "$work/binder.S"
awk '$1 != version {
         if (version != "") print "};"
         version=$1
         print version " { global:"
     }
     { print $2 ";" }
     END { print "};" }' "$work/binder-exports" > "$work/binder.map"
clang "${link[@]}" -shared -Wl,-soname,libbinder_ndk.so "-Wl,--version-script,$work/binder.map" \
    "$work/binder.S" -o "$work/libbinder_ndk.so"

aidl_imports=()
abi_libraries=()
aidl_flags=("${target[@]}" "${includes[@]}" -I"$work/aidl" -isystem "$work/cpp"
    -nostdinc++ -std=c++20 -fno-rtti -O2 -DNDEBUG -fPIC -DBINDER_STABILITY_SUPPORT
    "-ffile-prefix-map=$work=.")
build_interface() {
    local name=$1 version=$2 hash=$3 archive=$4 soname=$5
    local api=$work/api/$name source=$work/aidl/$name
    local -a aidl_files generated
    mkdir -p -- "$api" "$source"
    tar -xzf "$archive" -C "$api"
    [[ $(tail -n1 "$api/.hash") == "$hash" ]] || fail "unexpected frozen $name interface hash"
    find "$api" -type f -name '*.aidl' -print0 | sort -z > "$work/aidl-files"
    mapfile -d '' -t aidl_files < "$work/aidl-files"
    (( ${#aidl_files[@]} > 0 )) || fail "missing $name AIDL sources"
    LD_LIBRARY_PATH="$platform/aidl-host" "$platform/aidl-host/aidl" \
        --lang=ndk --structured --stability=vintf --min_sdk_version=29 --omit_invocation \
        "--version=$version" "--hash=$hash" "-I$api" "${aidl_imports[@]}" \
        "-h$work/aidl" "-o$source" "${aidl_files[@]}"
    aidl_imports+=("-I$api")
    find "$source" -type f -name '*.cpp' -print0 | sort -z > "$work/aidl-cpp"
    mapfile -d '' -t generated < "$work/aidl-cpp"
    (( ${#generated[@]} > 0 )) || fail "missing generated $name C++ sources"
    clang++ "${aidl_flags[@]}" "${link[@]}" -shared "-Wl,-soname,$soname" "$api_libs/crtbegin_so.o" \
        "${generated[@]}" "${abi_libraries[@]}" "$work/libbinder_ndk.so" "${runtime[@]}" \
        "$api_libs/crtend_so.o" -o "$work/$soname"
    abi_libraries+=("$work/$soname")
}

build_interface common2 2 c32ddfdeb69c6e4a8a45519e6f9a39c4b66fd99f "$platform/common2.tar.gz" android.hardware.common-V2-ndk.so
build_interface graphics7 7 83e58c8276ecf8c32a567b3830cd4d1c0b43bfdb "$platform/graphics7.tar.gz" android.hardware.graphics.common-V7-ndk.so
build_interface drm1 1 1b5e9159609b3aa05e2c7158f3a1488fda2250d1 "$inputs/drm1.tar.gz" android.hardware.drm.common-V1-ndk.so
composer_aidl=android.hardware.graphics.composer3-V5-ndk.so
build_interface composer5 5 07c2ff93a65553c0f274ab0f688fd55f42402fac "$inputs/composer5.tar.gz" "$composer_aidl"

awk 'BEGIN { print ".text" }
     /^[A-Za-z_][A-Za-z0-9_]*$/ {
         printf ".global %s\n.type %s, %%function\n%s: ret\n", $0, $0, $0
     }' "$headers/libdrm/core-symbols.txt" > "$work/libdrm.S"
clang "${link[@]}" -shared -Wl,-soname,libdrm.so "$work/libdrm.S" -o "$work/libdrm.so"

# This is the platform libdisplay-info generation rule. The PNP vendor
# name table is empty in AOSP while the EDID capability parser is intact.
display=$work/display-info
: > "$display/pnp.ids"
python3 "$display/tool/gen-search-table.py" "$display/pnp.ids" "$display/pnp-id-table.c" pnp_id_table
display_objects=()
for unit in cta cta-vic-table cvt displayid dmt-table edid gtf info log memory-stream pnp-id-table; do
    object=$work/objects/display-$unit.o
    clang "${target[@]}" -std=c11 -D_GNU_SOURCE -O2 -fPIC -I"$display" -I"$display/include" \
        -c "$display/$unit.c" -o "$object"
    display_objects+=("$object")
done

flags=("${target[@]}" "${includes[@]}" -I"$src" -I"$work/aidl" -I"$display/include"
    -I"$work/ui/include_vndk" -I"$work/ui/include" -I"$work/ui/include_types" -I"$work/math/include"
    -std=gnu++17 -nostdinc++ -isystem "$work/cpp" -fno-rtti -Wno-invalid-specialization
    -O2 -DNDEBUG -fPIC -fstack-protector-strong "-ffile-prefix-map=$work=."
    -DANDROID -DUSE_IMAPPER4_METADATA_API -DHAS_LIBDISPLAY_INFO '-DLOG_TAG="drmhwc"')
reporter_sources=(compositor/FlatteningController.cpp compositor/FlatteningEventAtomReporter.cpp
    stats/CompositionStatsAtomReporter.cpp stats/CountActiveDisplaysReporter.cpp
    stats/DisplayConfigurationResultReporter.cpp stats/DisplayHotplugConnectModeDetectedAtomReporter.cpp
    stats/DisplayRefreshRatesChangedAtomReporter.cpp)
awk -F'"' '
    /name: "drm_hwcomposer_(common|hwc3|service)"/ { group=1; next }
    /^}/ { group=0 }
    group && /\.cpp"/ { print $2 }
' "$src/Android.bp" > "$work/service-sources"
mapfile -t service_sources < "$work/service-sources"
service_sources+=(bufferinfo/legacy/BufferInfoLibdrm.cpp)
(( ${#service_sources[@]} == 50 )) || fail 'unexpected native Composer source selection'

mapfile -t translation_units < <(printf '%s\n' "${service_sources[@]}" "${reporter_sources[@]}" | sort -u)
for unit in "${translation_units[@]}"; do
    clang++ "${flags[@]}" -c "$src/$unit" -o "$work/objects/${unit//\//_}.o"
done
clang++ "${flags[@]}" -c "$headers/aidl-support/NativeHandle.cpp" -o "$work/objects/NativeHandle.o"
service_objects=()
reporter_objects=()
for unit in "${service_sources[@]}"; do service_objects+=("$work/objects/${unit//\//_}.o"); done
for unit in "${reporter_sources[@]}"; do reporter_objects+=("$work/objects/${unit//\//_}.o"); done

reporter=drm_hwcomposer_atom_reporter.so
service=android.hardware.composer.hwc3-service.drm
libs=("$work/libdrm.so" "$work/libbinder_ndk.so" "$inputs/target/libhardware.so" "$inputs/target/libui.so"
    "$minigbm/target/"lib{base,cutils,log,sync}.so "$hal/target/"lib{hidlbase,utils}.so "${runtime[@]}")
clang++ "${link[@]}" -shared "-Wl,-soname,$reporter" "$api_libs/crtbegin_so.o" \
    "${reporter_objects[@]}" "${libs[@]}" "$api_libs/crtend_so.o" -o "$vendor/lib64/$reporter"
clang++ "${link[@]}" -pie -Wl,-dynamic-linker,/system/bin/linker64 "$api_libs/crtbegin_dynamic.o" \
    "${service_objects[@]}" "${display_objects[@]}" "$work/objects/NativeHandle.o" \
    "$vendor/lib64/$reporter" "$work/$composer_aidl" "${libs[@]}" "$api_libs/crtend_android.o" \
    -o "$vendor/bin/hw/$service"

artifacts=("lib64/$reporter" "bin/hw/$service")
for path in "${artifacts[@]}"; do
    readelf -h -n -l -d --wide "$vendor/$path" > "$work/elf"
    readelf --dyn-syms --wide "$vendor/$path" > "$work/symbols"
    grep -Eq '^  Machine: +AArch64$' "$work/elf" &&
        grep -Eq '^  Android[[:space:]]' "$work/elf" &&
        ! grep -Eq 'GLIBC_|__ndk1|\(RPATH\)|\(RUNPATH\)|\[libsdm|\[libgralloccore' "$work/elf" "$work/symbols" ||
        fail "unexpected Android ELF at $path"
    awk -F'[][]' '/\(NEEDED\)/ { print $2 }' "$work/elf" > "$vendor/${path##*/}.needed"
done
grep -Fq '[Requesting program interpreter: /system/bin/linker64]' "$work/elf" ||
    fail 'unexpected Composer program interpreter'
for dependency in "$composer_aidl" "$reporter" libdrm.so; do
    grep -Fxq "$dependency" "$vendor/$service.needed" || fail "Composer is missing $dependency"
done
(cd -- "$vendor" && sha256sum -- "${artifacts[@]}" > SHA256SUMS)
install -m644 -- "$src/LICENSE" "$vendor/DRM-HWCOMPOSER-LICENSE"
install -m644 -- "$display/LICENSE" "$vendor/LIBDISPLAY-INFO-LICENSE"
mv -nT -- "$vendor" "$output"
[[ ! -d $vendor ]] || fail 'output appeared during build'

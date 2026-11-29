#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS allocator AIDL: %s\n' "$*" >&2; exit 1; }

[[ $# == 3 && -d $1 && -d $2 && ! -e $3 && ! -L $3 ]] ||
    fail "usage: ${0##*/} AOSP_INPUTS NDK_ROOT NEW_OUTPUT"
inputs=$(realpath -e -- "$1")
ndk=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
llvm=$ndk/toolchains/llvm/prebuilt/linux-x86_64
sysroot=$llvm/sysroot
api_libs=$sysroot/usr/lib/aarch64-linux-android/37
builtins=$llvm/lib/clang/21/lib/linux/libclang_rt.builtins-aarch64-android.a

work=$(mktemp -d -- "${output%/*}/.gbos-allocator-aidl.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -p -- "$work"/{api,cpp,headers,source,installed}
tar -xzf "$inputs/clang-libcxx-headers.tar.gz" -C "$work/cpp"
# The common headers in the Linux host toolchain link to the host config.
# Select the AOSP Android AArch64 platform config, including std::__1.
[[ -L $work/cpp/__config_site ]] || fail 'unexpected AOSP libc++ include layout'
rm -- "$work/cpp/__config_site"
install -m644 -- "$inputs/platform-config-site" "$work/cpp/__config_site"
grep -Fxq '#define _LIBCPP_ABI_NAMESPACE __1' "$work/cpp/__config_site" ||
    fail 'expected Android platform libc++ ABI namespace'
for header_set in binder-cpp binder-ndk binder-platform; do
    mkdir -- "$work/headers/$header_set"
    tar -xzf "$inputs/$header_set.tar.gz" -C "$work/headers/$header_set"
done

# Use the vendor-only VINTF exports and the current public Binder exports.
# Both source stubs have the same SONAME, so generate one link-only symbol
# table with their union. The vendor image supplies the actual Binder DSO.
readelf --dyn-syms --wide "$inputs/target/libbinder_ndk.so" "$api_libs/libbinder_ndk.so" |
    awk '$4 == "FUNC" && $5 == "GLOBAL" && $7 ~ /^[0-9]+$/ &&
         $8 ~ /^[A-Za-z_][A-Za-z0-9_]*@@LIBBINDER_NDK[0-9]*$/ {
             split($8, symbol, "@@"); print symbol[2], symbol[1]
         }' | sort -u > "$work/binder-exports"
awk 'seen[$2]++ { exit 1 } END { if (NR == 0) exit 1 }' "$work/binder-exports" ||
    fail 'conflicting Binder ABI export versions'
awk 'BEGIN { print ".text" }
     { printf ".global %s\n.type %s, %%function\n%s: ret\n", $2, $2, $2 }' \
    "$work/binder-exports" > "$work/binder-link.S"
awk '$1 != version {
         if (version != "") print "};"
         version = $1
         print version " { global:"
     }
     { print $2 ";" }
     END { print "};" }' "$work/binder-exports" > "$work/binder-link.map"
clang --target=aarch64-linux-android37 -fuse-ld=lld -shared -nostdlib \
    -Wl,-soname,libbinder_ndk.so \
    "-Wl,--version-script,$work/binder-link.map" "$work/binder-link.S" -o "$work/libbinder_ndk.so"

interfaces=(common2 graphics7 allocator3)
sonames=(android.hardware.common-V2-ndk.so android.hardware.graphics.common-V7-ndk.so
    android.hardware.graphics.allocator-V3-ndk.so)
versions=(2 7 3)
hashes=(c32ddfdeb69c6e4a8a45519e6f9a39c4b66fd99f 83e58c8276ecf8c32a567b3830cd4d1c0b43bfdb
    b061131f0ee5260aa8f779bf3569dfc861a1b89c)
aidl_includes=()
shared_imports=()
for index in "${!interfaces[@]}"; do
    interface=${interfaces[index]}
    api=$work/api/$interface
    source=$work/source/$interface
    name=${sonames[index]}
    mkdir -- "$api" "$source"
    tar -xzf "$inputs/$interface.tar.gz" -C "$api"
    [[ $(tail -n 1 -- "$api/.hash") == "${hashes[index]}" ]] ||
        fail "unexpected frozen interface hash for $name"
    aidl_includes+=("-I$api")
    find "$api" -type f -name '*.aidl' -print0 | sort -z > "$work/aidl_files"
    mapfile -d '' -t aidl_files < "$work/aidl_files"
    (( ${#aidl_files[@]} > 0 )) || fail "missing frozen source for $name"
    LD_LIBRARY_PATH="$inputs/aidl-host" "$inputs/aidl-host/aidl" \
        --lang=ndk --structured --stability=vintf --min_sdk_version=29 --omit_invocation \
        "--version=${versions[index]}" "--hash=${hashes[index]}" "${aidl_includes[@]}" \
        "-h$work/headers" "-o$source" "${aidl_files[@]}"
    find "$source" -type f -name '*.cpp' -print0 | sort -z > "$work/cpp_files"
    mapfile -d '' -t cpp_files < "$work/cpp_files"
    (( ${#cpp_files[@]} > 0 )) || fail "missing generated C++ source for $name"
    clang++ --target=aarch64-linux-android37 --sysroot="$sysroot" -fuse-ld=lld \
        -std=c++20 -O2 -DNDEBUG -DBINDER_STABILITY_SUPPORT -fPIC -fstack-protector-strong \
        -nostdinc++ -isystem "$work/cpp" -I"$work/headers" \
        -isystem "$work/headers/binder-cpp" -isystem "$work/headers/binder-ndk" \
        -isystem "$work/headers/binder-platform" -ffile-prefix-map="$work"=. \
        -nostdlib -shared "-Wl,-soname,$name" \
        -Wl,--no-undefined,--build-id=sha1,--strip-debug,-z,relro,-z,now,-z,max-page-size=16384 \
        "$api_libs/crtbegin_so.o" "${cpp_files[@]}" "${shared_imports[@]}" \
        "$work/libbinder_ndk.so" "$inputs/target/libc++.so" \
        "$api_libs/libc.so" "$api_libs/libm.so" "$api_libs/libdl.so" "$builtins" \
        "$api_libs/crtend_so.o" -o "$work/$name"
    shared_imports+=("$work/$name")
done

name=${sonames[2]}
library=$work/$name
readelf -h -n -d --wide -- "$library" > "$work/elf"
readelf --dyn-syms --wide -- "$library" > "$work/symbols"
grep -Eq '^  Machine: +AArch64$' "$work/elf" &&
    grep -Eq '^  Android[[:space:]]' "$work/elf" &&
    grep -Eq ' UND AIBinder_markVintfStability@LIBBINDER_NDK30' "$work/symbols" &&
    grep -Eq ' UND AIBinder_Class_setTransactionCodeToFunctionNameMap@LIBBINDER_NDK36' "$work/symbols" &&
    ! grep -Eq 'GLIBC_|__ndk1|\(RPATH\)|\(RUNPATH\)' "$work/elf" "$work/symbols" ||
    fail 'unexpected Android ELF identity or stability ABI'
awk -F'[][]' '/\(NEEDED\)/ { print $2 }' "$work/elf" > "$work/installed/NEEDED.txt"
for dependency in "${sonames[0]}" "${sonames[1]}" libbinder_ndk.so libc++.so; do
    grep -Fxq "$dependency" "$work/installed/NEEDED.txt" ||
        fail "missing allocator dependency $dependency"
done
install -m644 -- "$library" "$work/installed/$name"
printf 'android.hardware.graphics.allocator 3 %s\n' "${hashes[2]}" > "$work/installed/INTERFACE.txt"
(cd -- "$work/installed" && sha256sum -- "$name" > SHA256SUMS)
mv -nT -- "$work/installed" "$output"
[[ ! -d $work/installed ]] || fail 'output appeared during build'

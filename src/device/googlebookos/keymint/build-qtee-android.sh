#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 022

[[ $# == 2 && -d $1 && ! -e $2 && ! -L $2 ]] || {
    printf 'Usage: %s VERIFIED_ANDROID_BUILD_INPUTS NEW_OUTPUT_DIR\n' "${0##*/}" >&2
    exit 64
}
inputs=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
work=$(mktemp -d -- "${output%/*}/qtee-android.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
(cd "$inputs"; sha256sum --check --strict inputs.sha256)
mkdir "$work/stubs" "$work/result" "$work/src"
cp -a -- "$inputs/qcomtee" "$inputs/minkadaptor" "$work/src/"
patch --batch --forward --fuzz=0 -d "$work/src" -p1 -i "$inputs/qtee-endpoint.patch"

target=(--target=aarch64-linux-android35 --sysroot="$inputs/bionic")
common=("${target[@]}" -O2 -fPIC -fstack-protector-strong -mbranch-protection=standard -mno-outline-atomics
        -isystem "$inputs/bionic/include" -isystem "$inputs/bionic/android-uapi"
        -isystem "$inputs/bionic/uapi")
# Apply CFI to all sources without a toolchain-specific default exemption list.
cfi=(-flto -fsanitize=cfi-icall -fsanitize-cfi-cross-dso -fno-sanitize-ignorelist)
shared=(-fuse-ld=lld -nostdlib -shared -Wl,-z,relro,-z,now,-z,defs)

for soname in libc.so libm.so libdl.so liblog.so libminkdescriptor.so; do
    names=$inputs/bionic-exports/$soname
    {
        printf '.text\n'
        if [[ $soname != libminkdescriptor.so ]]; then
            awk '
                /^[A-Za-z_][A-Za-z_0-9]*$/ {
                    printf ".globl %s\n.type %s, %%function\n%s:\nret\n", $0, $0, $0
                    next
                }
                { exit 1 }
            ' "$names"
        fi
    } > "$work/stubs/link-only.S"
    clang "${target[@]}" "${shared[@]}" -Wl,-soname,"$soname" \
        "$work/stubs/link-only.S" -o "$work/stubs/$soname"
done

clang "${common[@]}" -I"$inputs/bionic" -DPLATFORM_SDK_VERSION=35 \
    -c "$inputs/bionic/crtbrand.S" -o "$work/crtbrand.o"
os_libs=(-L"$work/stubs" -Wl,--no-as-needed -lc -lm -ldl)
qcb=$inputs/qcbor
for source in UsefulBuf ieee754 qcbor_encode; do
    clang "${common[@]}" -fvisibility=hidden -I"$qcb/inc" \
        -c "$qcb/src/$source.c" -o "$work/$source.o"
done

qcom=$work/src/qcomtee
clang++ "${common[@]}" "${cfi[@]}" -std=c++20 -fno-exceptions -fno-rtti \
    -I"$qcom/src" -c "$inputs/qtee-endpoint.cpp" -o "$work/qtee-endpoint.o"
clang "${common[@]}" "${cfi[@]}" "${shared[@]}" -DUSE_QCBOR \
    -I"$qcom/include" -I"$qcom/src" -I"$qcb/inc" \
    -Wl,-soname,libqcomtee.so "$work/crtbrand.o" \
    "$qcom/src/qcomtee_object.c" "$qcom/src/objects/credentials_obj.c" "$qcom/src/objects/mem_obj.c" \
    "$work/qtee-endpoint.o" "$work/UsefulBuf.o" "$work/ieee754.o" "$work/qcbor_encode.o" "${os_libs[@]}" \
    -o "$work/result/libqcomtee.so"

mink=$work/src/minkadaptor
clang "${common[@]}" "${cfi[@]}" "${shared[@]}" \
    -I"$qcom/include" -I"$mink/include" -I"$mink/src" \
    -Wl,-soname,libminkadaptor.so "$work/crtbrand.o" \
    "$mink/src/mink_adaptor.c" "$mink/src/supplicant.c" "$mink/src/syscall.S" \
    -L"$work/result" -lqcomtee "${os_libs[@]}" -o "$work/result/libminkadaptor.so"

clang++ "${common[@]}" "${cfi[@]}" "${shared[@]}" -std=c++20 -fno-exceptions -fno-rtti \
    -I"$mink/include" -Wl,-soname,libukeqtee-client.so "$work/crtbrand.o" \
    "$inputs/qtee-client.cpp" -L"$work/result" -lminkadaptor \
    "${os_libs[@]}" -lminkdescriptor -o "$work/result/libukeqtee-client.so"

crt=$inputs/bionic/crt/libc/arch-common/bionic
clang "${common[@]}" -I"$inputs/bionic" -fno-stack-protector -c "$crt/crtbegin.c" -o "$work/crtbegin.o"
clang "${common[@]}" -I"$inputs/bionic" -c "$crt/crtend.S" -o "$work/crtend.o"
clang "${common[@]}" "${cfi[@]}" -std=c17 -c "$inputs/qtee-listener-oem.c" -o "$work/listener-oem.o"
clang++ "${common[@]}" "${cfi[@]}" -std=c++20 -fno-exceptions -fno-rtti \
    -Wall -Wextra -Werror -fPIE -fuse-ld=lld -nostdlib -pie \
    -Wl,-z,relro,-z,now,-z,defs,--dynamic-linker,/apex/com.android.runtime/bin/linker64 \
    "$work/crtbegin.o" "$work/crtbrand.o" "$work/listener-oem.o" -I"$mink/include" "$inputs/qtee-listenerd.cpp" \
    -L"$work/result" -lminkadaptor "${os_libs[@]}" -llog "$work/crtend.o" \
    -o "$work/result/uke-qtee-listenerd"

cat > "$work/loader-smoke.S" <<'EOF'
.text
.global _start
_start:
    mov x0, #0
    mov x8, #93
    svc #0
EOF
clang "${target[@]}" -fuse-ld=lld -nostdlib -pie -Wl,-z,relro,-z,now \
    -Wl,--dynamic-linker,/apex/com.android.runtime/bin/linker64 -Wl,--allow-shlib-undefined \
    "$work/crtbrand.o" "$work/loader-smoke.S" -L"$work/result" \
    -Wl,--no-as-needed -lukeqtee-client -o "$work/result/loader-smoke"

for library in libqcomtee.so libminkadaptor.so libukeqtee-client.so; do
    file=$work/result/$library
    readelf -h "$file" > "$work/header"
    readelf --notes --wide "$file" > "$work/notes"
    readelf --dyn-syms --wide "$file" > "$work/symbols"
    readelf --dynamic --wide "$file" > "$work/dynamic"
    grep -Eq '^  Machine: +AArch64$' "$work/header"
    grep -Eq '^  Android[[:space:]]' "$work/notes"
    grep -Eq 'GLOBAL[[:space:]]+DEFAULT[[:space:]]+[0-9]+[[:space:]]+__cfi_check$' "$work/symbols"
    grep -Fq '(SONAME)' "$work/dynamic"
    if grep -Eq 'GLIBC_|libc\.so\.6|\(RPATH\)|\(RUNPATH\)' "$work/symbols" "$work/dynamic"; then
        printf '%s has a glibc reference or an embedded search path\n' "$library" >&2
        exit 1
    fi
done
readelf --program-headers --wide "$work/result/uke-qtee-listenerd" > "$work/listener.segments"
readelf --dynamic --wide "$work/result/uke-qtee-listenerd" > "$work/listener.dynamic"
grep -Fq '/apex/com.android.runtime/bin/linker64' "$work/listener.segments"
grep -Eq '\(FLAGS_1\)[[:space:]]+Flags:.*\bNOW\b.*\bPIE\b' "$work/listener.dynamic"
grep -Fq '[libminkadaptor.so]' "$work/listener.dynamic"
grep -Fq '[liblog.so]' "$work/listener.dynamic"
if grep -Eq 'libc\.so\.6|libstdc\+\+\.so|\(RPATH\)|\(RUNPATH\)' "$work/listener.dynamic"; then
    printf 'Listener daemon has a host dependency or an embedded search path\n' >&2
    exit 1
fi
(cd "$work/result"; sha256sum libqcomtee.so libminkadaptor.so libukeqtee-client.so loader-smoke uke-qtee-listenerd > SHA256SUMS)
mv -nT -- "$work/result" "$output"
[[ ! -e $work/result ]]

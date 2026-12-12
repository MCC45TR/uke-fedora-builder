#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the x86-64 installer client on the same ARM64 COPR worker.
set -Eeuo pipefail
export LC_ALL=C
[[ $# == 5 && -d $1 && -d $2 && -f $3 && ! -e $4 && ! -L $4 && $5 =~ ^[1-9][0-9]*$ ]]
source=$(realpath -e -- "$1")
UKE_X86_SYSROOT=$(realpath -e -- "$2")
export UKE_X86_SYSROOT
ssl_archive=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
jobs=$5
mkdir "$output"
export UKE_X86_GCC="$UKE_X86_SYSROOT/usr/lib/gcc/x86_64-redhat-linux/16"
tools=x86_64-linux-gnu
for name in gcc g++ ar ranlib; do command -v "$tools-$name" >/dev/null; done
qemu=$(command -v qemu-x86_64-static || command -v qemu-x86_64)

# The cross compiler's default libgcc spec omits the glibc unwind runtime.
# Keep the two RPM-provided archives in GCC's regular static library group.
[[ -f $UKE_X86_GCC/libgcc.a && -f $UKE_X86_GCC/libgcc_eh.a ]]
export UKE_X86_LINK_SPECS="$output/fedora-static-libgcc.specs"
printf '*libgcc:\n%s/libgcc.a %s/libgcc_eh.a\n\n' "$UKE_X86_GCC" "$UKE_X86_GCC" > "$UKE_X86_LINK_SPECS"

cat > "$output/x86-cc" <<'CC'
#!/usr/bin/env bash
exec x86_64-linux-gnu-gcc --sysroot="$UKE_X86_SYSROOT" -specs="$UKE_X86_LINK_SPECS" -B"$UKE_X86_GCC/" \
    -B"$UKE_X86_SYSROOT/usr/lib64/" -isystem "$UKE_X86_GCC/include" \
    -isystem "$UKE_X86_SYSROOT/usr/include" "$@"
CC
cat > "$output/x86-cxx" <<'CXX'
#!/usr/bin/env bash
exec x86_64-linux-gnu-g++ --sysroot="$UKE_X86_SYSROOT" -specs="$UKE_X86_LINK_SPECS" -B"$UKE_X86_GCC/" \
    -B"$UKE_X86_SYSROOT/usr/lib64/" -isystem "$UKE_X86_SYSROOT/usr/include/c++/16" \
    -isystem "$UKE_X86_SYSROOT/usr/include/c++/16/x86_64-redhat-linux" \
    -isystem "$UKE_X86_SYSROOT/usr/include/c++/16/backward" -isystem "$UKE_X86_GCC/include" \
    -isystem "$UKE_X86_SYSROOT/usr/include" "$@"
CXX
chmod 755 "$output/x86-cc" "$output/x86-cxx"

tar -xzf "$ssl_archive" -C "$output"
ssl=$output/openssl-3.5.10
(
    cd "$ssl"
    unset CFLAGS CXXFLAGS LDFLAGS
    CC="$output/x86-cc" AR="$tools-ar" RANLIB="$tools-ranlib" \
        ./Configure linux-x86_64 no-shared no-dso no-module no-tests
    make -j"$jobs" build_libs
)
unset CFLAGS CXXFLAGS LDFLAGS
cmake -S "$source/src/device/xiaomi/uke/recoveryctl" -B "$output/build" -G Ninja \
    -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
    -DCMAKE_C_COMPILER="$output/x86-cc" -DCMAKE_CXX_COMPILER="$output/x86-cxx" \
    -DCMAKE_AR="$(command -v "$tools-ar")" -DCMAKE_RANLIB="$(command -v "$tools-ranlib")" \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF \
    -DUKE_JSONCPP_SOURCE="$source/jsoncpp" -DOPENSSL_USE_STATIC_LIBS=ON \
    -DOPENSSL_INCLUDE_DIR="$ssl/include" -DOPENSSL_CRYPTO_LIBRARY="$ssl/libcrypto.a" -DOPENSSL_SSL_LIBRARY="$ssl/libssl.a" \
    -DZLIB_INCLUDE_DIR="$UKE_X86_SYSROOT/usr/include" \
    -DZLIB_LIBRARY_RELEASE="$UKE_X86_SYSROOT/usr/lib64/libz.a" \
    -DLIBLZMA_INCLUDE_DIR="$UKE_X86_SYSROOT/usr/include" \
    -DLIBLZMA_LIBRARY_RELEASE="$UKE_X86_SYSROOT/usr/lib64/liblzma.a" \
    -DUKE_ZSTD_LIBRARY="$UKE_X86_SYSROOT/usr/lib64/libzstd.a" -DCMAKE_EXE_LINKER_FLAGS='-static -no-pie'
cmake --build "$output/build" --parallel "$jobs" --target uke-recoveryctl
tool=$output/build/uke-recoveryctl
readelf -hW "$tool" > "$output/elf.txt"
readelf -lW "$tool" >> "$output/elf.txt"
readelf -dW "$tool" >> "$output/elf.txt"
grep -Fq 'Advanced Micro Devices X86-64' "$output/elf.txt"
if grep -Eq 'INTERP|NEEDED' "$output/elf.txt"; then exit 1; fi
cat > "$output/run-x86-client" <<EOF
#!/bin/bash
exec "$qemu" "$tool" "\$@"
EOF
chmod 755 "$output/run-x86-client"
for sector in 512 4096; do
    RECOVERYCTL="$output/run-x86-client" TEST_GPT_SECTOR_SIZE=$sector bash "$source/tests/fastboot-installer-request.sh"
done

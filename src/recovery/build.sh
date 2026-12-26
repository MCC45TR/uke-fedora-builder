#!/usr/bin/bash
# SPDX-License-Identifier: MIT
set -euo pipefail
cd "$(dirname "$0")"
out=$(realpath -m "${1:?build directory}")
mkdir -p "$out"
cxx=(g++)
rust=(rustc --edition=2021)
if [[ ${2:-} == arm64 ]]; then
 root=${SENEMOS_ARM64_ROOT:?}
 cross=(--target=aarch64-redhat-linux --sysroot="$root" -fuse-ld=lld)
 cxx=(clang++ "${cross[@]}" -Wno-unused-command-line-argument)
 rust+=(--target aarch64-unknown-linux-gnu --sysroot "$root/usr" -C linker=clang++)
 for arg in "${cross[@]}"; do rust+=(-C link-arg="$arg"); done
fi
flags=(-std=c++20 -Wall -Wextra -Werror -O2 -fPIC -isystem "${DRM:-/usr/include}/libdrm" -isystem "${FT:-/usr/include/freetype2}")
if [[ -n ${DRM:-} && $DRM != /usr/include ]]; then flags+=(-isystem "$DRM"); fi
"${cxx[@]}" "${flags[@]}" -c ui.cpp -o "$out/ui.o"
"${cxx[@]}" "${flags[@]}" grafit_health_test.cpp -o "$out/health-test"
"${cxx[@]}" "${flags[@]}" grafit_light_test.cpp -o "$out/light-test"
"${cxx[@]}" "${flags[@]}" grafit_disk_test.cpp -o "$out/disk-test" -lz -lcrypto
"${cxx[@]}" "${flags[@]}" grafit_install_test.cpp -o "$out/install-test"
"${cxx[@]}" "${flags[@]}" -O1 grafit_ui_test.cpp -o "$out/ui-test" -l:libdrm.so.2 -l:libfreetype.so.6 -lz -lcrypto
# rustc passes -nodefaultlibs. GCC-generated AArch64 atomics in ui.o need libgcc after it.
link=(-C link-arg="$out/ui.o" -C link-arg=-l:libdrm.so.2 -C link-arg=-l:libfreetype.so.6 -C link-arg=-lstdc++ -C link-arg=-lz -C link-arg=-lcrypto -C link-arg=-lgcc)
"${rust[@]}" -D warnings -C opt-level=s -C panic=abort -C strip=symbols main.rs "${link[@]}" -o "$out/recovery"
"${rust[@]}" -D warnings --test main.rs "${link[@]}" -o "$out/tests"

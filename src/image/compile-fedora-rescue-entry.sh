#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Compile the native PID 1 before pairing it with verified enrollment data.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 2 && $(uname -m) == aarch64 ]] || {
    echo "Usage on AArch64: ${0##*/} FEDORA_RESCUE_PROFILE NEW_EXECUTABLE" >&2
    exit 2
}
case $1 in
    fedora) profile=(-DUKE_FEDORA_RESCUE_INIT) ;;
    fedora-usb) profile=(-DUKE_FEDORA_RESCUE_INIT -DUKE_FEDORA_USB_RESCUE_INIT) ;;
    axion) profile=() ;;
    *) printf 'Unknown rescue profile %s\n' "$1" >&2; exit 2 ;;
esac
[[ ! -e $2 && ! -L $2 ]]
output=$(realpath -m -- "$2")
source_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
stage=$(mktemp -- "${output}.XXXXXXXX")
trap 'rm -f -- "$stage"' EXIT
read -r -a compile_flags <<< "${CXXFLAGS:-}"
read -r -a link_flags <<< "${LDFLAGS:-}"
"${CXX:-g++}" "${compile_flags[@]}" -std=c++20 -Wall -Wextra -Werror "${profile[@]}" \
    -ffunction-sections -fdata-sections \
    "$source_dir/"axion-rescue-{init,layout,mapper}.cpp \
    "$source_dir/"protected-{cohort-auth,cohort-manifest,physical-cohort}.cpp \
    -o "$stage" "${link_flags[@]}" -Wl,--gc-sections -ldevmapper -lcrypto -lsystemd
readelf -hW "$stage" | awk '
    $1 == "Class:" && $2 == "ELF64" { class_ok = 1 }
    $1 == "Data:" && /little endian$/ { data_ok = 1 }
    $1 == "Machine:" && $2 == "AArch64" { machine_ok = 1 }
    END { exit !(class_ok && data_ok && machine_ok) }
'
chmod 0755 "$stage"
mv -T --no-clobber -- "$stage" "$output"
[[ ! -e $stage ]]

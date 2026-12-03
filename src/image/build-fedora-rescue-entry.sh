#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Build and enroll the standalone Fedora recovery PID 1 on the ARM64 producer.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'UKE_FEDORA_RESCUE_ENTRY_REJECTED: %s\n' "$*" >&2; exit 1; }

[[ $# == 10 ]] || {
    echo "Usage: ${0##*/} CARRIER RESCUE_BYTES SIGNED_INPUT COHORT_ID RELEASE KERNEL_SOURCE SPKI_PIN APPROVED_REQUEST REQUEST_SHA256 NEW_OUTPUT" >&2
    exit 2
}
[[ $(uname -m) == aarch64 && -f $1 && ! -L $1 && -d $3 && ! -L $3 &&
    -f $8 && ! -L $8 && $(stat -c %s -- "$8") -le 65536 && ! -e ${10} && ! -L ${10} ]]
carrier=$(realpath -e -- "$1")
carrier_state=$(stat -c '%d %i %s %y %z' -- "$carrier")
rescue_bytes=$2
signed_input=$(realpath -e -- "$3")
output=$(realpath -m -- "${10}")
repo=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
source_dir=$repo/packaging/rpm/protected-cohort-source-check/src/image
work=$(mktemp -d -- "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
# shellcheck source=src/image/fedora-rescue-request.sh
source "$repo/src/image/fedora-rescue-request.sh"
install -m0444 -- "$8" "$work/approved-request.json"
bindings=$(read_approved_fedora_rescue_request "$work/approved-request.json" "$9" "$7") ||
    fail 'approved request digest, signer or format differs'
read -r manifest_sha metadata_sha <<< "$bindings"
fedora_rescue_matches_request "$carrier" "$signed_input/manifest.bytes" "$manifest_sha" "$metadata_sha" ||
    fail 'manifest or carrier metadata differs from the approved request'

read -r -a compile_flags <<< "${CXXFLAGS:-}"
read -r -a link_flags <<< "${LDFLAGS:-}"
compile_flags+=(-std=c++20 -Wall -Wextra -Werror)
cxx=${CXX:-g++}

"$cxx" "${compile_flags[@]}" -DUKE_FEDORA_RESCUE_LAYOUT_CLI \
    "$source_dir/axion-rescue-layout.cpp" -o "$work/read-layout" "${link_flags[@]}"
"$cxx" "${compile_flags[@]}" -DUKE_COHORT_MANIFEST_CLI \
    "$source_dir/"protected-cohort-{auth,manifest}.cpp -o "$work/check-enrollment" "${link_flags[@]}" -lcrypto
# PID 1 uses the read-only physical owner without linking the AVB inspector.
"$cxx" "${compile_flags[@]}" -ffunction-sections -DUKE_FEDORA_RESCUE_INIT \
    "$source_dir/"axion-rescue-{init,layout,mapper}.cpp "$source_dir/"protected-{cohort-auth,cohort-manifest,physical-cohort}.cpp \
    -o "$work/uke-fedora-rescue-init" "${link_flags[@]}" -Wl,--gc-sections -ldevmapper -lcrypto -lsystemd

readelf -hW "$work/uke-fedora-rescue-init" | awk '
    $1 == "Class:" && $2 == "ELF64" { class_ok = 1 }
    $1 == "Data:" && /little endian$/ { data_ok = 1 }
    $1 == "Machine:" && $2 == "AArch64" { machine_ok = 1 }
    END { exit !(class_ok && data_ok && machine_ok) }
'
"$work/read-layout" "$carrier" "$rescue_bytes" > "$work/layout.json"
bash "$source_dir/stage-axion-rescue-enrollment.sh" --fedora-rescue \
    "$work/check-enrollment" "$signed_input" "$work/layout.json" "$4" "$5" "$6" "$7" "$work/result"
read -r start sectors < <(jq -er '.mapping | [.start_sector, .sectors] | @tsv' "$work/layout.json")
enrolled=$work/result/usr/lib/uke-fedora-rescue
fedora_rescue_matches_request "$carrier" "$enrolled/manifest.bytes" "$manifest_sha" "$metadata_sha" ||
    fail 'staged manifest or carrier metadata differs from the approved request'
fedora_rescue_matches_extent "$carrier" "$enrolled/manifest.bytes" "$start" "$sectors" ||
    fail 'carrier rescue extent differs from the approved manifest'
[[ $(stat -c '%d %i %s %y %z' -- "$carrier") == "$carrier_state" ]] ||
    fail 'carrier changed while preparing the entry tree'
install -Dm0755 -- "$work/uke-fedora-rescue-init" "$work/result/usr/libexec/uke-fedora-rescue-init"
chmod 0755 "$work/result/usr/libexec"
ln -s usr/libexec/uke-fedora-rescue-init "$work/result/init"
(
    cd -- "$work/result"
    sha256sum -- usr/libexec/uke-fedora-rescue-init usr/lib/uke-fedora-rescue/{policy,key.pub,manifest.bytes,manifest.sig}
) > "$work/result/SHA256SUMS"
chmod 0444 "$work/result/SHA256SUMS"
mv -T --no-clobber "$work/result" "$output"
test ! -e "$work/result"

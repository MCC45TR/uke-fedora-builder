#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Build and enroll the Fedora recovery PID 1 on the ARM64 producer.
set -Eeuo pipefail
export LC_ALL=C
umask 077

entry=uke-fedora-rescue
init_name=uke-fedora-rescue-init
enrollment_mode=(--fedora-rescue)
init_profile=(-DUKE_FEDORA_RESCUE_INIT)
usb_media=false
if [[ ${1:-} == --fedora-usb-rescue ]]; then
    shift
    usb_media=true
    init_name=uke-fedora-usb-rescue-init
    enrollment_mode=(--fedora-usb-rescue)
    init_profile+=(-DUKE_FEDORA_USB_RESCUE_INIT)
elif [[ ${1:-} == --axion-rescue ]]; then
    shift
    entry=uke-axion-rescue
    init_name=uke-axion-rescue-init
    enrollment_mode=()
    init_profile=()
fi
[[ $# == 8 ]] || {
    echo "Usage: ${0##*/} [--axion-rescue|--fedora-usb-rescue] CARRIER RESCUE_BYTES SIGNED_INPUT COHORT_ID RELEASE KERNEL_SOURCE SPKI_PIN NEW_OUTPUT" >&2
    exit 2
}
[[ $(uname -m) == aarch64 && -f $1 && ! -L $1 && -d $3 && ! -L $3 &&
    ! -e $8 && ! -L $8 ]]
carrier=$(realpath -e -- "$1")
carrier_state=$(stat -c '%d %i %s %y %z' -- "$carrier")
rescue_bytes=$2
signed_input=$(realpath -e -- "$3")
output=$(realpath -m -- "$8")
source_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
work=$(mktemp -d -- "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT

read -r -a compile_flags <<< "${CXXFLAGS:-}"
read -r -a link_flags <<< "${LDFLAGS:-}"
compile_flags+=(-std=c++20 -Wall -Wextra -Werror)
cxx=${CXX:-g++}

if [[ $entry == uke-axion-rescue ]]; then
    bash "$source_dir/inspect-axion-rescue-layout.sh" --image "$carrier" "$rescue_bytes" > "$work/layout.json"
elif [[ $usb_media == true ]]; then
    [[ $rescue_bytes =~ ^[1-9][0-9]{0,12}$ && $(stat -c '%s' -- "$carrier") == "$rescue_bytes" ]]
    ((rescue_bytes <= 2199023255552 && rescue_bytes % 4096 == 0))
    actual=$(sha256sum < "$carrier")
    jq -n --argjson bytes "$rescue_bytes" --arg sha256 "${actual%% *}" '
        {schema_version:1,layout:"fedora-standalone-usb-rescue-v1",container_bytes:$bytes,container_sha256:$sha256}
    ' > "$work/layout.json"
else
    "$cxx" "${compile_flags[@]}" -DUKE_FEDORA_RESCUE_LAYOUT_CLI \
        "$source_dir/axion-rescue-layout.cpp" -o "$work/read-layout" "${link_flags[@]}"
    "$work/read-layout" "$carrier" "$rescue_bytes" > "$work/layout.json"
fi
"$cxx" "${compile_flags[@]}" -DUKE_COHORT_MANIFEST_CLI \
    "$source_dir/"protected-cohort-{auth,manifest}.cpp -o "$work/check-enrollment" "${link_flags[@]}" -lcrypto
"$cxx" "${compile_flags[@]}" "${init_profile[@]}" -ffunction-sections -fdata-sections \
    "$source_dir/"axion-rescue-{init,layout,mapper}.cpp "$source_dir/"protected-{cohort-auth,cohort-manifest,physical-cohort}.cpp \
    -o "$work/$init_name" "${link_flags[@]}" -Wl,--gc-sections -ldevmapper -lcrypto -lsystemd

readelf -hW "$work/$init_name" | awk '
    $1 == "Class:" && $2 == "ELF64" { class_ok = 1 }
    $1 == "Data:" && /little endian$/ { data_ok = 1 }
    $1 == "Machine:" && $2 == "AArch64" { machine_ok = 1 }
    END { exit !(class_ok && data_ok && machine_ok) }
'
bash "$source_dir/stage-axion-rescue-enrollment.sh" "${enrollment_mode[@]}" \
    "$work/check-enrollment" "$signed_input" "$work/layout.json" "$4" "$5" "$6" "$7" "$work/result"
enrolled=$work/result/usr/lib/$entry
if [[ $usb_media == false ]]; then
    read -r start sectors < <(jq -er '.mapping | [.start_sector, .sectors] | @tsv' "$work/layout.json")
    expected=$(tail -n +2 -- "$enrolled/manifest.bytes" | jq -er '.verity.container_sha256')
    actual=$(dd if="$carrier" bs=1M iflag=skip_bytes,count_bytes,fullblock \
        skip="$((start * 512))" count="$((sectors * 512))" status=none | sha256sum)
    [[ ${actual%% *} == "$expected" ]]
fi
[[ $(stat -c '%d %i %s %y %z' -- "$carrier") == "$carrier_state" ]]
install -Dm0755 -- "$work/$init_name" "$work/result/usr/libexec/$init_name"
chmod 0755 "$work/result/usr/libexec"
ln -s "usr/libexec/$init_name" "$work/result/init"
(
    cd -- "$work/result"
    sha256sum -- "usr/libexec/$init_name" "usr/lib/$entry/"{policy,key.pub,manifest.bytes,manifest.sig}
) > "$work/result/SHA256SUMS"
chmod 0444 "$work/result/SHA256SUMS"
mv -T --no-clobber "$work/result" "$output"
test ! -e "$work/result"

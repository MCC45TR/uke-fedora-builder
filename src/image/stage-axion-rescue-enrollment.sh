#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host-side enrollment for the verified Fedora initramfs payload.
set -Eeuo pipefail
export LC_ALL=C
umask 077

profile=--axion-rescue
layout_profile=axion-uke-rescue-v1
logical_group=senemos_recovery
enrollment_name=uke-axion-rescue
if [[ ${1:-} == --fedora-rescue || ${1:-} == --fedora-usb-rescue ]]; then
    profile=$1
    shift
    layout_profile=fedora-standalone-rescue-v1
    logical_group=fedora_volumes
    enrollment_name=uke-fedora-rescue
fi
[[ $# == 8 ]] || {
    echo "Usage: ${0##*/} [--fedora-rescue|--fedora-usb-rescue] VERIFIER SIGNED_INPUT CARRIER_READBACK COHORT_ID RELEASE KERNEL_SOURCE SPKI_PIN NEW_OUTPUT" >&2
    exit 2
}
verifier=$(realpath -e -- "$1")
input=$(realpath -e -- "$2")
layout=$(realpath -e -- "$3")
cohort=$4
release=$5
source=$6
pin=$7
output=$(realpath -m -- "$8")
[[ -x $verifier && -f $layout && ! -L $3 && $(stat -c %s "$layout") -le 16384 && -d $input && ! -L $2 &&
    $cohort =~ ^[a-f0-9]{32}$ && $release =~ ^[1-9][0-9]*\.[0-9]+\.[0-9]+-[1-9][0-9]*-unstable$ &&
    $source =~ ^[a-f0-9]{40}$ && $pin =~ ^[a-f0-9]{64}$ && ! -e $output && ! -L $8 ]]

work=$(mktemp -d "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
result=$work/result
enrollment=$result/usr/lib/$enrollment_name
mkdir -p -- "$enrollment"
for name in key.pub manifest.bytes manifest.sig; do
    [[ -f $input/$name && ! -L $input/$name && $(stat -c %s "$input/$name") -le 65536 ]]
    install -m0444 -- "$input/$name" "$enrollment/$name"
done
verify=("$verifier" "$profile" "$enrollment/key.pub" "$pin" "$enrollment/manifest.bytes" "$enrollment/manifest.sig"
    "$cohort" "$release" "$source")
if [[ $profile == --fedora-usb-rescue ]]; then
    observed=$(jq -er '
        select(keys == ["container_bytes","container_sha256","layout","schema_version"] and
            .schema_version == 1 and .layout == "fedora-standalone-usb-rescue-v1") |
        select(.container_bytes | type == "number" and . == floor and . > 0 and
            . <= 2199023255552 and . % 4096 == 0) |
        select(.container_sha256 | test("^[0-9a-f]{64}$")) |
        [.container_bytes, .container_sha256] | @tsv
    ' "$layout")
    read -r bytes sha256 <<< "$observed"
    "${verify[@]}" "$bytes" > "$work/admission.json"
    jq -e --argjson bytes "$bytes" --arg sha256 "$sha256" '
        .signature_verified == true and .container_bytes == $bytes and .container_sha256 == $sha256
    ' "$work/admission.json" >/dev/null
else
    observed=$(jq -er --arg profile "$layout_profile" --arg group "$logical_group" '
        select(.schema_version == 1 and .layout == $profile and
            .logical_partition == "fedora_rescue" and .logical_group == $group and
            .verified_metadata_slots == [0,1,2]) |
        [.super_bytes, 4096, .mapping.start_sector, .mapping.sectors] |
        select(all(.[]; type == "number" and . == floor and . > 0 and . <= 2199023255552)) | @tsv
    ' "$layout")
    read -r super block start sectors <<< "$observed"
    "${verify[@]}" "$super" "$block" "$start" "$sectors" > "$work/admission.json"
    jq -e --argjson start "$start" --argjson sectors "$sectors" '
        .signature_verified == true and .extent_matched == true and .start_sector == $start and .sectors == $sectors
    ' "$work/admission.json" >/dev/null
fi
printf 'schema_version=1\ncohort_id=%s\nkernel_release=%s\nkernel_source_commit=%s\nsigner_spki_sha256=%s\n' \
    "$cohort" "$release" "$source" "$pin" > "$enrollment/policy"
chmod 0444 "$enrollment/policy"
chmod 0755 "$result" "$result/usr" "$result/usr/lib" "$enrollment"
mv -T --no-clobber "$result" "$output"
test ! -e "$result"

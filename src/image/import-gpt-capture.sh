#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Verify a Senemos GPT capture and retain a native GPT backup on the PC.
set -Eeuo pipefail
export LC_ALL=C
umask 077
reject() { printf 'GPT capture refused. %s\n' "$1" >&2; exit 1; }
[[ $# == 3 ]] || reject "Usage: ${0##*/} GPT_TOOL CAPTURE_FILE NEW_OUTPUT_DIR"
tool=$(realpath -e -- "$1")
[[ -x $tool && -f $2 && ! -L $2 && ! -e $3 && ! -L $3 ]] || reject 'Expected an owned capture file and a new output directory.'
(( $(stat -c %s "$2") <= 65536 )) || reject 'Capture exceeds its protocol size limit.'
out=$(realpath -m -- "$3")
work=$(mktemp -d "${out}.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
export URE_OPERATION_COORDINATOR=$work/coordinator
mkdir "$work/result"
result=$work/result
dd if="$2" of="$result/capture.bin" bs=65537 count=1 iflag=fullblock status=none
(( $(stat -c %s "$result/capture.bin") <= 65536 )) || reject 'Capture changed during import.'
digest() { sha256sum < "$1" | cut -d ' ' -f 1; }

exec 3< "$result/capture.bin"
IFS= read -r -u 3 version
[[ $version == 'UKE-GPT-CAPTURE 1' ]] || reject 'Unknown capture protocol.'
read -r -u 3 sector capacity unit extra
[[ $sector == 512 || $sector == 4096 ]] || reject 'Unsupported logical sector size.'
[[ $capacity =~ ^[1-9][0-9]{4,11}$ && $unit =~ ^(-|[a-f0-9]{64})$ && -z $extra ]] || reject 'Invalid capture geometry or unit identity.'
(( capacity <= 549755813888 && capacity % sector == 0 && capacity / sector >= 128 )) ||
    reject 'Capture capacity is out of range.'

names=(protective_mbr primary_header primary_table backup_table backup_header)
offsets=(0 "$sector" "$((2*sector))" "$((capacity-sector-16384))" "$((capacity-sector))")
lengths=("$sector" "$sector" 16384 16384 "$sector")
hashes=()
for i in "${!names[@]}"; do
    read -r -u 3 name offset bytes expected extra
    [[ $name == "${names[i]}" && $offset == "${offsets[i]}" && $bytes == "${lengths[i]}" &&
       $expected =~ ^[a-f0-9]{64}$ && -z $extra ]] || reject 'Unexpected GPT region.'
    hashes+=("$expected")
done
disk=$work/gpt-only.raw
truncate -s "$capacity" "$disk"
for i in "${!names[@]}"; do
    region=$work/${names[i]}.bin
    dd bs="${lengths[i]}" count=1 iflag=fullblock status=none <&3 > "$region"
    [[ $(stat -c %s "$region") == "${lengths[i]}" && $(digest "$region") == "${hashes[i]}" ]] ||
        reject 'Captured GPT bytes changed or were truncated.'
    dd if="$region" of="$disk" bs="$sector" seek="$((offsets[i]/sector))" conv=notrunc status=none
done
dd bs=1 count=1 status=none <&3 > "$work/trailing"
exec 3<&-
[[ ! -s $work/trailing ]] || reject 'Unexpected extra capture bytes.'

"$tool" gpt backup --image "$disk" --sector-size "$sector" --profile uke-provision-v1 --output "$result/gpt" > "$work/tool.json" ||
    reject "$(jq -er '.error.message' "$work/tool.json")"
"$tool" gpt verify "$result/gpt" > /dev/null
jq -e '.healthy==true and .copies_match==true and
       ([.partitions[] | select(.label=="userdata")]|length)==1 and
       ([.partitions[] | select(.label=="super")]|length)==1' "$result/gpt/partition-table.json" >/dev/null ||
    reject 'The capture does not contain two consistent Android GPT copies.'
jq -n --arg unit "$unit" --arg sha "$(digest "$result/capture.bin")" \
    --arg gpt "$(digest "$result/gpt/manifest.json")" --argjson capacity "$capacity" --argjson sector "$sector" '
    {schema:1,format:"uke-provision-gpt-capture",capture_sha256:$sha,gpt_manifest_sha256:$gpt,
     logical_sector_bytes:$sector,disk_bytes:$capacity,requires_live_identity_binding:true,
     unit_identity_sha256:(if $unit=="-" then null else $unit end)}
' > "$result/capture.json"
(cd "$result"; sha256sum capture.bin capture.json gpt/SHA256SUMS > SHA256SUMS)
mv -T --no-clobber -- "$result" "$out"
[[ ! -e $result ]]

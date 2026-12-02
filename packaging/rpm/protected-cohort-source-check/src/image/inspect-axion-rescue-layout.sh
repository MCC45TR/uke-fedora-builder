#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Read the dedicated rescue extent without mounting or changing either OS.
# Block-mode callers must first select the unique physical Uke super device.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'UKE_AXION_RESCUE_REJECTED: %s\n' "$*" >&2; exit 1; }
[[ $# == 3 ]] || fail 'expected --image FILE or --block DEVICE, followed by the enrolled rescue byte count'
mode=$1
input=$2
rescue_bytes=$3
[[ $rescue_bytes =~ ^[1-9][0-9]{0,12}$ ]] || fail 'invalid rescue byte count'
case $mode in
    --image) [[ -f $input && ! -L $input ]] || fail 'expected a full raw regular image' ;;
    --block) [[ -b $input ]] || fail 'expected a block device' ;;
    *) fail 'unknown input mode' ;;
esac
exec 4< "$input"
device=/proc/self/fd/4
if [[ $mode == --image ]]; then
    [[ -f $device ]] || fail 'opened input is not a regular image'
    capacity=$(stat -Lc %s "$device")
else
    [[ -b $device && $(blockdev --getss "$device") == 4096 ]] || fail 'invalid opened block device'
    capacity=$(blockdev --getsize64 "$device")
fi
[[ $capacity =~ ^[1-9][0-9]{0,12}$ ]] || fail 'invalid super capacity'
((capacity <= 2199023255552 && capacity > rescue_bytes && capacity % 4096 == 0 && rescue_bytes % 4096 == 0)) ||
    fail 'unsupported super or rescue geometry'
cmp -s -n 4096 /dev/zero "$device" || fail 'raw super reserved prefix differs'

work=$(mktemp -d "${TMPDIR:-/tmp}/uke-axion-rescue.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
prefix=$work/prefix
dd if="$device" of="$prefix" bs=1048576 count=1 iflag=fullblock status=none
[[ $(stat -c %s "$prefix") == 1048576 ]] || fail 'truncated metadata prefix'

# liblp falls back from a damaged primary table to the backup. Inspect
# both independently, in sparse scratch images with the other copy zeroed.
metadata_start=$((4096 + 2 * 4096))
metadata_span=$((3 * 65536))
for copy in primary backup; do
    view=$work/$copy
    cp --sparse=always -- "$prefix" "$view"
    truncate -s "$capacity" "$view"
    masked_start=$metadata_start
    [[ $copy != primary ]] || masked_start=$((metadata_start + metadata_span))
    dd if=/dev/zero of="$view" bs=4096 count="$((metadata_span / 4096))" \
        seek="$((masked_start / 4096))" conv=notrunc status=none
done
dump() (
    ulimit -v 262144
    ulimit -f 128
    timeout --signal=TERM --kill-after=1s 5s lpdump "$@"
)
sectors=$((rescue_bytes / 512))
physical_limit=$((capacity / 512))
inspect_roles() {
    jq -e --argjson capacity "$capacity" --argjson rescue "$rescue_bytes" '
        (.block_devices | length) == 1 and .block_devices[0].name == "super" and
        (.block_devices[0].size | tonumber) == $capacity and
        (.block_devices[0].block_size | tonumber) == 4096 and
        (.block_devices[0].alignment | tonumber) == 1048576 and
        ([.partitions[].name] as $names | ($names | length) == ($names | unique | length)) and
        ([.groups[] | select(.name == "senemos_recovery") | .maximum_size | tonumber] == [$rescue]) and
        ([.partitions[] | select(.group_name == "senemos_recovery") |
            [.name, (.size | tonumber), .is_dynamic]] == [["fedora_rescue", $rescue, true]]) and
        ([.partitions[] | select(.name == "system_a") | .group_name] == ["xiaomi_dynamic_partitions_a"]) and
        ([.partitions[] | select(.name == "system_b") | .group_name] == ["xiaomi_dynamic_partitions_b"])
    ' "$work/slot.json" >/dev/null
}
inspect_extent() {
    grep -Fxq 'Metadata slot count: 3' "$work/slot.txt" &&
        grep -Fxq 'Metadata max size: 65536 bytes' "$work/slot.txt" &&
        grep -Fxq 'Header flags: virtual_ab_device' "$work/slot.txt" &&
        grep -Fxq '  First sector: 2048' "$work/slot.txt" ||
        fail 'unexpected AxionOS metadata format'
    awk -v count="$sectors" -v limit="$physical_limit" '
        function number(s) { return s ~ /^(0|[1-9][0-9]{0,12})$/ }
        /^Partition table:$/ { active = 1; next }
        /^Super partition layout:$/ { active = 0; complete = 1; next }
        !active { next }
        /^  Name:/ { name = $2; extents = 0; next }
        /^  Attributes:/ && name == "fedora_rescue" { readonly = ($2 == "readonly" && NF == 2); next }
        /^  Extents:/ { extents = 1; next }
        /^--/ { extents = 0; next }
        !extents { next }
        {
            if (!number($1) || $2 != ".." || !number($3) || $1 > $3 || $3 >= limit) exit 1
            if ($4 == "zero" && NF == 4 && name != "fedora_rescue") next
            if ($4 != "linear" || $5 != "super" || NF != 6 || !number($6)) exit 1
            start = $6 + 0
            size = $3 - $1 + 1
            if (start < 2048 || start % 8 || size % 8 || start + size > limit) exit 1
            if (name == "fedora_rescue") {
                if (++rescues != 1 || $1 != 0 || size != count) exit 1
                rescue = start
            } else {
                starts[++rows] = start
                ends[rows] = start + size
            }
        }
        END {
            if (!complete || !readonly || rescues != 1) exit 1
            for (i = 1; i <= rows; ++i)
                if (starts[i] < rescue + count && ends[i] > rescue) exit 1
            printf "%.0f\n", rescue
        }
    ' "$work/slot.txt"
}
start=
verified=()
for slot in 0 1 2; do
    available=false
    for copy in primary backup; do
        view=$work/$copy
        if dump --slot="$slot" "$view" > "$work/slot.txt" 2> "$work/diagnostic"; then
            :
        else
            status=$?
            [[ $status == 66 ]] && grep -Fxq 'Failed to read metadata.' "$work/diagnostic" ||
                fail "metadata inspection did not complete for $copy slot $slot"
            continue
        fi
        dump --slot="$slot" --json "$view" > "$work/slot.json" 2> "$work/diagnostic" ||
            fail "cannot read roles in $copy slot $slot"
        inspect_roles || fail "$copy slot $slot does not separate the Android and rescue roles"
        found=$(inspect_extent) || fail "invalid or overlapping rescue extent in $copy slot $slot"
        [[ -z $start || $start == "$found" ]] || fail 'rescue extent changes between metadata copies'
        start=$found
        available=true
        verified+=("$copy:$slot")
    done
    [[ $available == true ]] || fail "neither metadata copy is readable in slot $slot"
done
cmp -s -n 1048576 "$prefix" "$device" || fail 'super metadata changed during inspection'
copies=$(printf '%s\n' "${verified[@]}" | jq -Rsc 'split("\n")[:-1]')
jq -n --argjson bytes "$rescue_bytes" --argjson capacity "$capacity" \
    --argjson start "$start" --argjson sectors "$sectors" --argjson copies "$copies" '
    {schema_version:1, layout:"axion-uke-rescue-v1", super_bytes:$capacity,
     logical_partition:"fedora_rescue", logical_group:"senemos_recovery",
     verified_metadata_slots:[0,1,2], verified_metadata_copies:$copies, rescue_bytes:$bytes,
     mapping:{start_sector:$start,sectors:$sectors},
     rescue_payload_authenticated:false, block_mapping_created:false}'

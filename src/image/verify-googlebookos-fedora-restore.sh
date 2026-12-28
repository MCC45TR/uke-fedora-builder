#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke Fedora restore verification: %s\n' "$*" >&2; exit 1; }

[[ $# == 3 && -f $1 && ! -L $1 && $2 =~ ^[a-f0-9]{64}$ && -f $3 && ! -L $3 ]] ||
    fail "usage: ${0##*/} RESTORE_ZIP EXPECTED_SHA256 CURRENT_BOOTLOADER_GEOMETRY"
exec 3< "$1"
archive=/proc/self/fd/3
archive_stat=$(stat -Lc '%d:%i:%s:%y:%z' "$archive")
digest=$(sha256sum -- "$archive")
[[ ${digest%% *} == "$2" ]] || fail 'the ZIP digest differs from the saved receipt'
geometry=$3
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=src/image/fastboot-requirements.sh
source "$root/fastboot-requirements.sh"
# shellcheck source=src/device/googlebookos-fastboot-partitions.sh
source "$root/../device/googlebookos-fastboot-partitions.sh"
destinations=("${googlebookos_boot_destinations[@]}" "${googlebookos_data_destinations[@]}")
names=$(printf '%s\n' "${destinations[@]}" | jq -R . | jq -s .)
jq -e '.schema_version == 1 and .source == "bootloader-fastboot" and
    (.current_slot == "a" or .current_slot == "b") and
    all(.partitions[]; . % 4096 == 0)' "$geometry" >/dev/null || fail 'expected current bootloader geometry'
requirements=$(fastboot_partition_requirements "$names" "$geometry") || fail 'invalid current partition geometry'

work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
records=(README.txt android-info.txt fastboot-info.txt restore-plan.json super-layout.json)
entries=("${records[@]}")
for partition in "${destinations[@]}"; do entries+=("$partition.img"); done
printf '%s\n' "${entries[@]}" SHA256SUMS | sort > "$work/expected-members"
zipinfo -1 "$archive" | sort > "$work/members"
cmp -s "$work/expected-members" "$work/members" || fail 'unexpected, missing or duplicate ZIP entries'

length() {
    unzip -l "$archive" "$1" | awk -v name="$1" '$1 ~ /^[0-9]+$/ && $4 == name {print $1; count++} END {exit (count != 1)}'
}
unpack_record() {
    local size
    size=$(length "$1") || return 1
    (( size > 0 && size <= 65536 )) || return 1
    unzip -p "$archive" "$1" > "$work/$1" || return 1
    [[ $(stat -c %s "$work/$1") == "$size" ]]
}
for entry in "${records[@]}" SHA256SUMS; do unpack_record "$entry" || fail "invalid $entry"; done
printf '%s\nrequire unlocked=yes\nrequire snapshot-update-status=none\nrequire current-slot=a|b\n' "$requirements" > "$work/android.expected"
cmp -s "$work/android.expected" "$work/android-info.txt" || fail 'the ZIP targets different partition capacities or requirements'
{
    printf 'version 1\n'
    for partition in "${destinations[@]}"; do printf 'flash %s %s.img\n' "$partition" "$partition"; done
} > "$work/fastboot.expected"
cmp -s "$work/fastboot.expected" "$work/fastboot-info.txt" || fail 'unexpected Fastboot commands or destination order'
slot=$(jq -er --argjson names "$names" --slurpfile geometry "$geometry" '
    select(.schema_version == 1 and .product == "uke" and .source == "offline-fedora-ext4-snapshot" and
        .ordered_flash_destinations == $names and .partition_bytes == $geometry[0].partitions and
        .userdata_policy == "preserve_ext4_allocated_blocks") |
    .restore_slot | select(. == "a" or . == "b")' "$work/restore-plan.json") || fail 'inconsistent restore plan'

for entry in "${entries[@]}"; do
    if [[ -f $work/$entry ]]; then
        digest=$(sha256sum -- "$work/$entry")
    else
        partition=${entry%.img}
        capacity=$(jq -er --arg name "$partition" '.partitions[$name]' "$geometry")
        if [[ $partition == super || $partition == userdata ]]; then
            digest=$(unzip -p "$archive" "$entry" | {
                dd bs=28 count=1 iflag=fullblock status=none | tee "$work/header"
                cat
            } | sha256sum)
            [[ $(stat -c %s "$work/header") == 28 ]] || fail "short sparse header for $partition"
            read -r magic version sizes size blocks < <(od -An -v --endian=little -N20 -tu4 "$work/header" | xargs)
            (( magic == 3978755898 && version == 1 && sizes == 786460 && size == 4096 &&
               blocks > 0 && blocks * size <= capacity )) || fail "invalid sparse extent for $partition"
            [[ $partition != super || $((blocks * size)) == "$capacity" ]] || fail 'incomplete super extent'
        else
            [[ $(length "$entry") == "$capacity" ]] || fail "invalid raw length for $partition"
            digest=$(unzip -p "$archive" "$entry" | sha256sum)
        fi
    fi
    printf '%s  %s\n' "${digest%% *}" "$entry"
done > "$work/recomputed"
sort "$work/SHA256SUMS" > "$work/manifest.sorted"
sort "$work/recomputed" > "$work/recomputed.sorted"
cmp -s "$work/recomputed.sorted" "$work/manifest.sorted" || fail 'the payload digests differ'
[[ $(stat -Lc '%d:%i:%s:%y:%z' "$archive") == "$archive_stat" ]] || fail 'the archive changed during verification'

printf 'Fedora restore ZIP verified for the measured Uke geometry. Restore slot %s.\n' "$slot"

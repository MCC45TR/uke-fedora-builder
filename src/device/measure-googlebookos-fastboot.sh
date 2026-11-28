#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
shopt -s extglob

fail() { printf 'GooglebookOS fastboot measurement: %s\n' "$*" >&2; exit 1; }

[[ $# == 1 && -n $1 && $1 != -* ]] || fail "usage: ${0##*/} FASTBOOT_SERIAL"
serial=$1
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$root/preflight.sh"
source "$root/googlebookos-fastboot-partitions.sh"

for tool in fastboot jq timeout; do
    command -v "$tool" >/dev/null || fail "missing host tool $tool"
done
for expected in product=uke is-userspace=no slot-count=2 unlocked=yes snapshot-update-status=none; do
    name=${expected%=*}
    value=$(device_fastboot_value "$serial" "$name") || fail "cannot read $name"
    [[ $value == "${expected#*=}" ]] || fail "unexpected $name"
done
slot=$(device_fastboot_value "$serial" current-slot) || fail 'cannot read current-slot'
[[ $slot == a || $slot == b ]] || fail 'unrecognized current-slot'

records=()
for partition in "${googlebookos_boot_destinations[@]}" "${googlebookos_data_destinations[@]}"; do
    value=$(device_fastboot_value "$serial" "partition-size:$partition") || fail "cannot read size of $partition"
    [[ $value =~ ^0[xX]([0-9a-fA-F]{1,16})$ ]] || fail "invalid size of $partition"
    digits=${BASH_REMATCH[1]##+(0)}
    size=$(device_size_number "0x$digits") || fail "invalid size of $partition"
    ((size > 0 && size <= 2199023255552 && size % 4096 == 0)) || fail "unsupported size of $partition"
    records+=("$partition"$'\t'"$size")
done

[[ $(device_fastboot_value "$serial" current-slot) == "$slot" &&
   $(device_fastboot_value "$serial" snapshot-update-status) == none ]] || fail 'device state changed during measurement'
printf '%s\n' "${records[@]}" | jq -Rn --arg slot "$slot" '
    {schema_version:1,product:"uke",source:"bootloader-fastboot",current_slot:$slot,
     partitions:([inputs | split("\t") | {(.[0]):(.[1]|tonumber)}] | add)}'

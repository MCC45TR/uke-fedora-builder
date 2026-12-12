#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Emit the initial 4 MiB UKEBOOT v1 image on the installation PC.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail() { printf '%s\n' "$*" >&2; exit 2; }
[[ $# == 6 ]] || fail 'Expected state, Fedora, userdata, super, optional rescue and epoch PARTUUIDs.'

valid_uuid() {
    [[ $1 =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ && $1 != 00000000-0000-0000-0000-000000000000 ]]
}
declare -A roles=()
for uuid in "$1" "$2" "$3" "$4"; do
    valid_uuid "$uuid" && [[ ! -v 'roles[$uuid]' ]] || fail 'Expected distinct nonzero lowercase GPT PARTUUIDs.'
    roles[$uuid]=1
done
if [[ $5 != - ]]; then
    valid_uuid "$5" && [[ ! -v 'roles[$5]' ]] || fail 'Invalid or duplicate Fedora rescue PARTUUID.'
fi
valid_uuid "$6" || fail 'Expected a nonzero lowercase installation epoch UUID.'

uuid_bytes() {
    local digits=${1//-/} pos
    for ((pos=0; pos<32; pos+=2)); do printf '%b' "\\x${digits:pos:2}"; done
}

work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
record=$work/record
{
    # Keep the field order and padding in Senemos state.hpp's v1 encode().
    printf 'UKEBOOT\001\001\000\000\000\000\000\000\000'
    uuid_bytes "$1"
    printf '\000\001\000\002\005'
    head -c 11 /dev/zero
    uuid_bytes "$2"
    uuid_bytes "$3"
    uuid_bytes "$4"
    if [[ $5 == - ]]; then head -c 16 /dev/zero; else uuid_bytes "$5"; fi
    uuid_bytes "$6"
    head -c 3964 /dev/zero
} > "$record"
# The first four bytes of the gzip trailer are the little-endian IEEE CRC32.
gzip -n -c -- "$record" | tail -c 8 | head -c 4 > "$work/crc"
[[ $(wc -c < "$record") == 4092 && $(wc -c < "$work/crc") == 4 ]]
cat "$record" "$work/crc"
head -c "$((1024*1024-4096))" /dev/zero
cat "$record" "$work/crc"
head -c "$((3*1024*1024-4096))" /dev/zero

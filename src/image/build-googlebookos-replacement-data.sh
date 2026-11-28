#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'GooglebookOS replacement data: %s\n' "$*" >&2; exit 1; }

[[ $# == 2 ]] || fail "usage: ${0##*/} GEOMETRY_JSON NEW_OUTPUT_DIR"
[[ -f $1 && ! -L $1 && ! -e $2 && ! -L $2 ]] || fail 'expected a regular geometry file and a new output directory'
geometry=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
parent=${output%/*}
[[ -d $parent ]] || fail 'output parent is missing'

metadata_bytes=$(jq -er 'select(.product == "uke") | .partitions.metadata |
    select(type == "number" and . == floor and . >= 16777216 and . <= 1073741824 and . % 4096 == 0)' "$geometry")
userdata_seed_bytes=1048576
jq -e --argjson seed "$userdata_seed_bytes" 'select(.product == "uke") | .partitions.userdata |
    select(type == "number" and . == floor and . > $seed and . <= 2199023255552 and . % 4096 == 0)' \
    "$geometry" >/dev/null

available=$(df -B1 --output=avail -- "$parent" | tail -n1)
((available >= metadata_bytes + userdata_seed_bytes + 1073741824)) || fail 'insufficient build and operating space'
work=$(mktemp -d -- "$parent/.gbos-replacement-data.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/output"

truncate -s "$metadata_bytes" "$work/output/metadata.img"
mke2fs -q -F -t ext4 -b 4096 -L metadata -O '^orphan_file' \
    -E 'lazy_itable_init=0,lazy_journal_init=0' "$work/output/metadata.img"
e2fsck -fn "$work/output/metadata.img"
[[ $(stat -c %s -- "$work/output/metadata.img") == "$metadata_bytes" ]] || fail 'metadata size changed during format'

# fs_mgr detects the empty header and requests format through vold on first boot.
truncate -s "$userdata_seed_bytes" "$work/output/userdata.img"
cmp -n "$userdata_seed_bytes" -- "$work/output/userdata.img" /dev/zero

(cd -- "$work/output"; sha256sum metadata.img userdata.img > SHA256SUMS)
mv -nT -- "$work/output" "$output"
[[ ! -d $work/output ]] || fail 'output directory appeared during the build'

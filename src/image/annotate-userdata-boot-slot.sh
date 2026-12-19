#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Derive the updater's canonical slot headers from a verified userdata boot image.
set -Eeuo pipefail
export LC_ALL=C
[[ $# == 4 && -f $1 && ! -L $1 && $2 =~ ^[a-f0-9]{64}$ && $3 =~ ^[ab]$ && ! -e $4 && ! -L $4 ]]
input=$1 digest=$2 slot=$3 output=$4
[[ $(stat -c %s "$input") == 100663296 ]]
printf '%s  %s\n' "$digest" "$input" | sha256sum --check --strict --quiet
[[ $(head -c 8 "$input") == 'ANDROID!' ]]
[[ $(od -An -N4 -j40 -tu4 "$input" | tr -d ' ') == 4 ]]
command='senemos.root=userdata senemos.super=seed4-v1'
cmp -s <(dd if="$input" bs=1 skip=44 count=1536 status=none) \
    <(printf '%s' "$command"; head -c "$((1536-${#command}))" /dev/zero)
suffix=" androidboot.slot_suffix=_$slot"
(set -o noclobber; cat -- "$input" > "$output")
offset=$((44+${#command}))
printf '%s' "$suffix" | dd of="$output" bs=1 seek="$offset" conv=notrunc status=none
cmp -s <(head -c "$offset" "$input") <(head -c "$offset" "$output")
cmp -s <(tail -c "+$((offset+${#suffix}+1))" "$input") <(tail -c "+$((offset+${#suffix}+1))" "$output")
[[ $(dd if="$output" bs=1 skip="$offset" count="${#suffix}" status=none) == "$suffix" ]]

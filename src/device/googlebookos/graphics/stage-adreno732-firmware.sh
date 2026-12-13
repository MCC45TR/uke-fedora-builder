#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke Adreno 732 firmware: %s\n' "$*" >&2; exit 1; }

[[ $# == 3 && -d $1 && -f $2 && ! -e $3 && ! -L $3 ]] ||
    fail "usage: ${0##*/} VERIFIED_FIRMWARE_DIRECTORY SHA256_MANIFEST NEW_VENDOR_OVERLAY"
firmware=$(realpath -e -- "$1")
manifest=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
[[ $output != "$firmware"/* ]] || fail 'place the output outside the firmware directory'
work=$(mktemp -d -- "${output%/*}/.gbos-adreno732.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
target=$work/vendor/firmware/qcom
mkdir -p -- "$target"

for name in gen71100_gmu.bin gen71100_sqe.fw gen71100_zap.mbn; do
    digest=$(awk -v name="$name" 'NF == 2 && ($2 == name || $2 == "*" name) { print $1 }' "$manifest")
    [[ $digest =~ ^[0-9a-f]{64}$ && -s $firmware/$name && -f $firmware/$name && ! -L $firmware/$name ]] ||
        fail "expected a verified regular firmware file for $name"
    install -m 644 -- "$firmware/$name" "$target/$name"
    printf '%s  %s\n' "$digest" "$target/$name" | sha256sum -c --strict - || fail "digest mismatch for $name"
done

mv -nT -- "$work/vendor" "$output"
[[ ! -d $work/vendor ]] || fail 'output appeared during staging'

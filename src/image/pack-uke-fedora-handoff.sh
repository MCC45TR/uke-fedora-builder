#!/usr/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
export LC_ALL=C

fail() { printf '%s\n' "$1" >&2; exit 1; }

[[ $# == 5 ]] || fail 'Usage: pack-uke-fedora-handoff.sh UBOOT_BOOT UBOOT_SHA256 FEDORA_BOOT FEDORA_SHA256 OUTPUT'
uboot=$1
fedora=$3
out=$5
page=4096
arena=$((12 * 1024 * 1024))
capacity=$((96 * 1024 * 1024))

verify_input() {
    local input=$1 expected=$2 actual
    [[ -f $input && ! -L $input && $expected =~ ^[0-9a-f]{64}$ ]] || fail 'Expected a regular input file and its SHA-256'
    actual=$(sha256sum < "$input")
    [[ ${actual%% *} == "$expected" ]] || fail "Input hash mismatch: $input"
}

read_le() {
    local file=$1 offset=$2 bytes=$3
    od -An -j "$offset" -N "$bytes" -t "u$bytes" --endian=little -- "$file" | tr -d '[:space:]'
}

validate_header() {
    local file=$1
    [[ $(head -c 8 -- "$file") == 'ANDROID!' && $(read_le "$file" 40 4) == 4 &&
       $(read_le "$file" 20 4) == 1584 && $(read_le "$file" 12 4) == 0 &&
       $(read_le "$file" 1580 4) == 0 && $(read_le "$file" "$((page + 56))" 4) == 1682788929 &&
       $(read_le "$file" "$((page + 8))" 8) == 0 ]] || fail "Unsupported Android v4 or ARM64 Image header: $file"
}

verify_input "$uboot" "$2"
verify_input "$fedora" "$4"
[[ ! -e $out && ! -L $out ]] || fail 'Output already exists'
validate_header "$uboot"
validate_header "$fedora"

uboot_file=$(stat -c %s -- "$uboot")
fedora_file=$(stat -c %s -- "$fedora")
fedora_bytes=$(read_le "$fedora" 8 4)
fedora_span=$(read_le "$fedora" "$((page + 16))" 8)
fedora_flags=$(read_le "$fedora" "$((page + 24))" 8)
[[ $(read_le "$uboot" 8 4) == "$arena" && $(read_le "$uboot" "$((page + 16))" 8) == "$arena" &&
   $uboot_file == "$((page + arena))" ]] || fail 'Unexpected U-Boot RAM arena'
[[ ${#fedora_span} -le 8 && ${#fedora_flags} -le 2 ]] || fail 'Unsupported Fedora Image span or flags'
((fedora_bytes >= page && fedora_bytes <= fedora_span &&
  fedora_flags & 8 && !(fedora_flags & 1) && fedora_flags < 16 &&
  fedora_file >= page + fedora_bytes && fedora_file <= capacity)) || fail 'Unsupported Fedora Image extent or placement'

span=$((arena + fedora_span))
end=$((page + (span + page - 1) / page * page))
((end <= capacity)) || fail 'Combined Image exceeds 96 MiB'

umask 077
temp=$(mktemp -- "${out}.tmp.XXXXXXXX")
trap 'rm -f -- "$temp"' EXIT

dd if="$fedora" of="$temp" bs="$page" count=1 status=none
dd if="$uboot" of="$temp" bs="$page" skip=1 seek=1 count="$((arena / page))" conv=notrunc status=none
dd if="$fedora" of="$temp" bs="$page" skip=1 seek="$((1 + arena / page))" \
    count="$fedora_bytes" iflag=count_bytes,fullblock conv=notrunc status=none
perl -e 'print pack("V", $ARGV[0])' "$span" | dd of="$temp" bs=1 seek=8 conv=notrunc status=none
perl -e 'print pack("Q<", $ARGV[0])' "$span" | dd of="$temp" bs=1 seek="$((page + 16))" conv=notrunc status=none
truncate -s "$end" -- "$temp"

[[ $(read_le "$temp" 8 4) == "$span" && $(read_le "$temp" "$((page + 16))" 8) == "$span" ]] || fail 'Combined header readback mismatch'
cmp -n 8 -- "$temp" "$fedora"
cmp -n "$((page - 12))" -i 12 -- "$temp" "$fedora"
cmp -n 16 -i "$page" -- "$temp" "$uboot"
cmp -n "$((arena - 24))" -i "$((page + 24))" -- "$temp" "$uboot"
cmp -n "$fedora_bytes" -i "$((page + arena)):$page" -- "$temp" "$fedora"
cmp -n "$((end - page - arena - fedora_bytes))" -i "$((page + arena + fedora_bytes)):0" -- "$temp" /dev/zero
ln -T -- "$temp" "$out"
sha256sum -- "$out"

#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Host only. Package a prepared clean Fedora root. Refuse to overwrite.
set -euo pipefail
umask 077
mode=${1:?keep-files or keep-system}
root=$(realpath -e "${2:?clean root directory}")
key=$(realpath -e "${3:?RSA signing key}")
output=$(realpath -m "${4:?output file}")
[[ $root != / && $output != "$root/"* && $key != "$root/"* && ! -e $output ]]
[[ $mode == keep-files || $mode == keep-system ]]
baseline=$(<"$root/usr/lib/uke/reset-baseline")
[[ $baseline =~ ^[0-9a-f]{64}$ && -d $root/home && ! -L $root/home && -z $(ls -A "$root/home") ]]
awk -F: 'NF!=7||($3>=1000&&$3!=65534){exit 1}' "$root/etc/passwd"
tmp=$(mktemp -d "$(dirname "$output")/.bundle.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
tar -C "$root" --one-file-system --numeric-owner --xattrs --acls --selinux --zstd -cf "$tmp/root" .
unpacked=$(du -sb "$root" | cut -f1)
cd "$tmp"
printf '%s\n' 'uke-reset-v1 xiaomi,uke aarch64 ext4' "$mode" "$baseline" "$(stat -c %s root)" "$unpacked" "$(sha256sum root | cut -d' ' -f1)" > manifest
openssl dgst -sha256 -sign "$key" -out signature manifest
little_endian(){
 local i
 for i in 0 8 16 24; do printf '%b' "\\$(printf '%03o' "$(( ($1>>i)&255 ))")"; done
}
{
 printf 'UKERST01'
 little_endian "$(stat -c %s manifest)"
 little_endian "$(stat -c %s signature)"
 cat manifest signature root
} > bundle
ln bundle "$output"

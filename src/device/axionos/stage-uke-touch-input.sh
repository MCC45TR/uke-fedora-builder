#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the locked AxionOS touchscreen settings under the Senemos evdev name.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 2 ]] || {
    printf 'Usage: %s STOCK_ODM_IMAGE NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
[[ -f $1 && ! -e $2 && ! -L $2 ]]
stock=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
here=$(cd -- "$(dirname -- "$0")" && pwd)
lock=$here/uke-2.9-20261123/logical-images.json
stock_hash=$(jq -er '.stock_images["odm.img"] | select(test("^[0-9a-f]{64}$"))' "$lock")
printf '%s  %s\n' "$stock_hash" "$stock" | sha256sum --check --strict --status

work=$(mktemp -d -- "${output%/*}/.axion-touch-input.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd -- "$work"
mkdir -p result/odm/usr/{idc,keylayout}

# frameworks/native uses the case-sensitive canonical name for the native SPI device.
device_name='Xiaomi Pad 7 Touchscreen'
alias_name=$(printf '%s' "$device_name" | tr -c 'A-Za-z0-9_-' '_')
donor_name=NVTCapacitiveTouchScreen
for section in idc keylayout; do
    case $section in
        idc) suffix=idc; label=vendor_idc_file ;;
        keylayout) suffix=kl; label=vendor_keylayout_file ;;
    esac
    reference=usr/$section/$donor_name.$suffix
    target=usr/$section/$alias_name.$suffix
    debugfs -R "stat /$target" "$stock" > missing.log 2>&1
    grep -Fq 'File not found by ext2_lookup' missing.log
    debugfs -R "stat /$reference" "$stock" > inode.log 2>&1
    grep -Eq '^Inode: [1-9][0-9]* +Type: regular +Mode: +0644 ' inode.log
    grep -Eq '^User: +0 +Group: +0 ' inode.log
    grep -Eq '^Links: 1 ' inode.log
    debugfs -R "ea_get -f expected.$suffix /$reference security.selinux" "$stock" 2>> debugfs.log
    printf 'u:object_r:%s:s0\0' "$label" | cmp -- - "expected.$suffix"
    debugfs -R "dump /$reference result/odm/$target" "$stock" 2>> debugfs.log
    [[ -s result/odm/$target ]]
    printf 'odm/%s\todm/%s\n' "$target" "$reference"
done > result/references.tsv

# Admit only the standard donor settings. The driver already applies its DT position transform.
idc=result/odm/usr/idc/$alias_name.idc
grep -vE '^[[:blank:]]*(#|$)' "$idc" |
    cmp -- - <(printf '%s\n'         'device.internal = 1' 'touch.deviceType = touchScreen'         'touch.orientationAware = 1' 'touch.wake = 1')
keylayout=result/odm/usr/keylayout/$alias_name.kl
awk '
    /^[[:blank:]]*(#|$)/ {next}
    NF != 4 || $1 != "key" || $2 != 143 || $3 != "WAKEUP" || $4 != "WAKE" {exit 1}
    {count++}
    END {if (count != 1) exit 1}
' "$keylayout"

printf '%s  %s\n' "$stock_hash" "$stock" | sha256sum --check --strict --status
(
    cd result
    sha256sum "odm/usr/idc/$alias_name.idc" "odm/usr/keylayout/$alias_name.kl" references.tsv > SHA256SUMS
)
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

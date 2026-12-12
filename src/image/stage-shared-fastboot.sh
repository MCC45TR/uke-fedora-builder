#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Bind the independently verified Android boot set to the Fedora kernel in the ZIP.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 6 && -d $1 && -d $6 && -f $4 ]]
input=$(realpath -e -- "$1")
pin=$2
release=$3
kernel=$4
kernel_manifest=$5
output=$(realpath -e -- "$6")
[[ $pin =~ ^[0-9a-f]{64}$ && $release =~ ^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-unstable$ ]]
source_receipt=$input/axion-cohort.json
[[ -f $source_receipt && ! -L $source_receipt && $(stat -c %s "$source_receipt") -le 32768 ]]
[[ -f $kernel_manifest && ! -L $kernel_manifest && $(stat -c %s "$kernel_manifest") -le 32768 ]] || {
    printf '%s\n' 'The signed kernel package must provide its shared boot manifest.' >&2
    exit 1
}
work=$(mktemp -d -- "$output/.shared-files.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
digest() { sha256sum < "$1" | cut -d ' ' -f 1; }
install -m644 -- "$source_receipt" "$work/shared-android-cohort.json"
receipt=$work/shared-android-cohort.json
[[ $(digest "$receipt") == "$pin" ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
jq -se --slurpfile kernel "$kernel_manifest" \
    --slurpfile stock "$here/../device/axionos/uke-2.9-20261208-gms/stock-companions.json" \
    --arg image "$(digest "$kernel")" -f "$here/verify-axion-gms-companions.jq" "$receipt" >/dev/null
jq -e --arg release "$release" --slurpfile kernel "$kernel_manifest" '
    def digest: type=="string" and test("^[0-9a-f]{64}$");
    def image_size: type=="number" and .==floor and .>0 and .<=34359738368;
    ["boot.img","vbmeta.img","vbmeta_system.img","init_boot.img","vendor_boot.img","dtbo.img","recovery.img",
     "system.img","vendor.img","odm.img","system_ext.img","system_dlkm.img","vendor_dlkm.img","product.img"] as $required |
    . as $cohort |
    .schema_version==1 and .evidence_class=="source-built" and .boot_profile=="systemd-shared-v1" and
    .release_id==$release and all(.receipt_sha256,.vbmeta_digest,.android_payload_sha256; digest) and
    all($required[]; . as $name | ($cohort.images[$name]|digest) and ($cohort.image_bytes[$name]|image_size)) and
    ($kernel|length)==1 and ($kernel[0] |
        .schema_version==1 and .release_id==$release and .boot_profile=="systemd-shared-v1" and
        (.android_bootstrap |
            .evidence_class=="prelink" and .payload_sha256==$cohort.android_payload_sha256 and
            .vbmeta_system_sha256==$cohort.images["vbmeta_system.img"]))
' "$receipt" >/dev/null

for file in boot.img vbmeta.img vbmeta_system.img; do
    [[ -f $input/$file && ! -L $input/$file ]]
    install -m644 -- "$input/$file" "$work/shared-$file"
    expected=$(jq -er --arg file "$file" '.images[$file]' "$receipt")
    bytes=$(jq -er --arg file "$file" '.image_bytes[$file]' "$receipt")
    [[ $(digest "$work/shared-$file") == "$expected" && $(stat -c %s "$work/shared-$file") == "$bytes" ]]
done
boot=$work/shared-boot.img
[[ $(stat -c %s "$boot") == 100663296 && $(head -c 8 "$boot") == 'ANDROID!' ]]
read -r size ramdisk os_version header reserved1 reserved2 reserved3 reserved4 version < <(
    od --endian=little -An -tu4 -w36 -j8 -N36 "$boot"
)
signature=$(od --endian=little -An -tu4 -j1580 -N4 "$boot" | tr -d ' ')
[[ $size =~ ^[1-9][0-9]*$ && $size == "$(stat -Lc %s "$kernel")" && $ramdisk == 0 &&
   $os_version == 570425768 && $header == 1584 && $version == 4 && $signature == 0 &&
   $reserved1 == 0 && $reserved2 == 0 && $reserved3 == 0 && $reserved4 == 0 ]]
(( size >= 64 && size <= 100663296 - 4096 ))
cmp -n "$size" "$kernel" "$boot" 0 4096
for file in "$work/shared-vbmeta.img" "$work/shared-vbmeta_system.img"; do
    bytes=$(stat -c %s "$file")
    [[ $(head -c 4 "$file") == AVB0 ]] && ((bytes >= 256 && bytes <= 8192)) || exit 1
done

for file in shared-android-cohort.json shared-boot.img shared-vbmeta.img shared-vbmeta_system.img; do
    [[ ! -e $output/$file && ! -L $output/$file ]]
done
mv -t "$output" -- "$work"/shared-*

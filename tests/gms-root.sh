#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Non-bootable host fixtures. Exercise the checks before requesting a signature.
set -Eeuo pipefail
export LC_ALL=C
umask 077
repo=$(cd "$(dirname "$0")/.." && pwd)
stock=$repo/src/device/axionos/uke-2.9-20261208-gms/stock-companions.json
lib=$repo/src/image/axion-gms-root.sh
tmp=$(mktemp -d)
trap 'find "$tmp" -depth -delete' EXIT
cd "$tmp"
mkdir images
boot=images/boot.img
child=images/vbmeta_system.img
printf 'ANDROID!\x00\x10\0\0\0\0\0\0\xa8\x01\0\x22\x30\x06' > "$boot"
truncate -s 100663296 "$boot"
printf '\004' | dd of="$boot" bs=1 seek=40 conv=notrunc status=none
printf ARMd | dd of="$boot" bs=1 seek=4152 conv=notrunc status=none
printf 'ANDROID!' > images/recovery.img
truncate -s 104857600 images/recovery.img
truncate -s 4096 "$child"
printf '\002' | dd of="$child" bs=1 seek=31 conv=notrunc status=none
printf '\001' | dd of="$child" bs=1 seek=119 conv=notrunc status=none
image=$(dd if="$boot" bs=4096 skip=1 count=1 status=none | sha256sum | cut -d ' ' -f1)
jq '.images' "$stock" > inventory.json
jq --arg image "$image" '{pins:{profile_id,fastboot_sha256},image:{common_image_sha256:$image}}' "$stock" > pair.json
jq -n --arg image "$image" '
    {release_id:"fixture",boot:{kernel_sha256:$image},android_bootstrap:{
     release_id:"fixture",usb_udc:"a600000.ssusb",storage_admission:"uke-separate-fedora-v1",
     persist_block_readonly:true,metadata_encryption:"wrappedkey_v0",tee_driver:"qcomtee",snapshot_backend:"dm-snapshot",
     fstab_sha256:"06ae577f807947251cf7bb950cf6965091f3982166eff936e02c82b7f3366619",
     reference_vbmeta_system_sha256:"599addde0f0edd5b42a998094780975201443e8b63c6f580129620985ec624be",
     first_stage_module_names:["dm_mod","dm_bufio","dm_verity","dm_snapshot","dm_default_key","phy_qcom_qmp_ufs",
       "qcom_ice","ufs_qcom","qcomtee","erofs","fuse","system_heap","zram","qcom_stats","snd_rawmidi","usb_f_midi"]}}' > kernel.json
check() {
    bash -euo pipefail -c 'fail(){ echo "$*" >&2; exit 1; }; source "$1"; verify_gms_signing_inputs . "$2"' _ "$lib" "$stock"
}
reject() {
    if check 2>reason; then echo "Accepted $1" >&2; exit 1; fi
    grep -Fq -- "$2" reason || { cat reason >&2; exit 1; }
}
check
for rule in '.storage_admission="shared"' '.persist_block_readonly=false' '.metadata_encryption=""' \
    '.tee_driver=""' '.snapshot_backend="unknown"' '.fstab_sha256=""' '.usb_udc=""' '.ota_sha256="other"' \
    '.first_stage_module_names|=reverse' '.first_stage_module_names+=["qcomtee"]' \
    '.first_stage_module_names-=["system_heap"]' '.release_id="other"'; do
    mv kernel.json good
    jq ".android_bootstrap |= ($rule)" good > kernel.json
    reject "$rule" 'Refuse mismatched'
    mv good kernel.json
done
for img in dtbo init_boot vendor_boot product system_ext; do
    jq --arg img "$img.img" '.images | .[$img].sha256="different"' "$stock" > inventory.json
    reject "$img" 'Refuse mismatched'
done
jq '.images' "$stock" > inventory.json
alter() {
    printf '\001' | dd of="$1" bs=1 seek="$2" conv=notrunc status=none
    reject "$1 offset $2" "$3"
    printf '\000' | dd of="$1" bs=1 seek="$2" conv=notrunc status=none
}
alter "$boot" 12 'bare shared'
alter "$boot" 44 'command line'
alter "$boot" 4157 'Refuse mismatched'
alter "$boot" 100663295 'Unexpected data'
alter "$child" 123 'Invalid boot or signed child'
check

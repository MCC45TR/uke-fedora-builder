#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Compose and independently read back Uke Fedora boot-volume test fixtures.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 3 && -d $1 && -d $2 && ! -e $3 && ! -L $3 ]] || {
    echo "Usage: ${0##*/} EFI_TREE EXT4_BOOT_TREE NEW_OUTPUT" >&2
    exit 2
}
efi=$(realpath "$1")
boot=$(realpath "$2")
output=$(realpath -m "$3")
[[ -s $efi/EFI/BOOT/BOOTAA64.EFI && -d $boot/loader/entries ]]
[[ -z $(find "$efi" "$boot" ! -type f ! -type d -print -quit) ]]

# Measured 512 GB POCO Pad X1 physical super. Keep 1 MiB for liblp
# metadata and alignment. The two boot volumes consume the former rescue span.
capacity=11274289152
alignment=1048576
swap_bytes=8589934592
efi_bytes=536870912
boot_bytes=$((capacity - alignment - swap_bytes - efi_bytes))
group_size=$((capacity - alignment))
metadata=65536
slots=3
group=fedora_volumes
names=(system_a fedora_esp fedora_boot)
sizes=("$swap_bytes" "$efi_bytes" "$boot_bytes")
labels=(linux_swap FEDORA_EFI FEDORA_BOOT)
types=(swap vfat ext4)

parent=${output%/*}
[[ -d $parent ]]
(( $(df -PB1 "$parent" | awk 'NR==2{print $4}') >= capacity*3 + 2147483648 ))
read -r inode_count free_inodes < <(df -Pi "$parent" | awk 'NR==2{print $2,$4}')
(( inode_count == 0 || free_inodes >= 128 ))
work=$(mktemp -d "$parent/.fedora-boot-volumes.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
for index in "${!names[@]}"; do truncate -s "${sizes[index]}" "$work/${names[index]}.img"; done
mkswap --pagesize 4096 --label "${labels[0]}" "$work/system_a.img"
mkfs.vfat -F 32 -n "${labels[1]}" "$work/fedora_esp.img"
MTOOLS_SKIP_CHECK=1 mcopy -s -i "$work/fedora_esp.img" "$efi/EFI" ::/
mkfs.ext4 -q -F -b 4096 -E lazy_itable_init=0,lazy_journal_init=0 -L "${labels[2]}" \
    -d "$boot" "$work/fedora_boot.img"
lp_args=(--device-size "$capacity" --super-name super --alignment "$alignment"
    --metadata-size "$metadata" --metadata-slots "$slots" --group "$group:$group_size")
images=()
for index in "${!names[@]}"; do
    name=${names[index]}
    lp_args+=(--partition "$name:none:${sizes[index]}:$group")
    images+=(--image "$name=$work/$name.img")
done
lpmake "${lp_args[@]}" --output "$work/super_empty.img"
lpmake "${lp_args[@]}" "${images[@]}" --sparse --output "$work/super.img"
simg2img "$work/super.img" "$work/decoded.raw"
[[ $(stat -c %s "$work/decoded.raw") == "$capacity" ]]
projection='{partitions,block_devices,groups,super_device}'
lpdump --json "$work/super_empty.img" | jq -Sc "$projection" > "$work/expected.json"
jq -e --arg group "$group" --argjson capacity "$capacity" --argjson swap "$swap_bytes" \
    --argjson esp "$efi_bytes" --argjson boot "$boot_bytes" '
    .block_devices == [{name:"super",size:($capacity|tostring),block_size:"4096",alignment:"1048576"}] and
    [.partitions[] | select(.is_dynamic and .group_name==$group) | [.name,(.size|tonumber)]]
        == [["system_a",$swap],["fedora_esp",$esp],["fedora_boot",$boot]]
' "$work/expected.json" >/dev/null
for slot in 0 1 2; do
    lpdump --slot "$slot" --json "$work/decoded.raw" | jq -Sc "$projection" | cmp "$work/expected.json" -
done
mkdir "$work/readback"
for index in "${!names[@]}"; do
    name=${names[index]}
    lpunpack -p "$name" "$work/decoded.raw" "$work/readback"
    image=$work/readback/$name.img
    cmp "$work/$name.img" "$image"
    [[ $(blkid -p -s TYPE -o value "$image") == "${types[index]}" &&
       $(blkid -p -s LABEL -o value "$image") == "${labels[index]}" ]]
    case $name in
        fedora_esp)
            fsck.vfat -n "$image"
            mcopy -i "$image" ::/EFI/BOOT/BOOTAA64.EFI "$work/readback.efi"
            cmp "$efi/EFI/BOOT/BOOTAA64.EFI" "$work/readback.efi"
            ;;
        fedora_boot)
            e2fsck -fn "$image"
            debugfs -R 'stat /loader/entries' "$image" | grep -q 'Type: directory'
            ;;
    esac
    unlink "$image"
done
jq -nc --argjson cap "$capacity" --argjson swap "$swap_bytes" --argjson esp "$efi_bytes" \
    --argjson boot "$boot_bytes" '{
    super_bytes:$cap, logical_volumes:[
        {name:"system_a",label:"linux_swap",format:"swap",bytes:$swap},
        {name:"fedora_esp",label:"FEDORA_EFI",format:"vfat",mount:"/boot/efi",bytes:$esp},
        {name:"fedora_boot",label:"FEDORA_BOOT",format:"ext4",mount:"/boot",bytes:$boot}
    ],three_metadata_slots_verified:true,logical_payloads_byte_matched:true,
    firmware_boot_tested:false,installable:false
}' > "$work/manifest.json"
mkdir "$output"
mv "$work/"{super.img,super_empty.img,manifest.json} "$output/"
(cd "$output"; sha256sum super.img super_empty.img manifest.json > SHA256SUMS)

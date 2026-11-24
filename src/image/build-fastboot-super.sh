#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host/Actions assembly only. Inputs/output are regular files, never devices.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 3 || $# == 4 ]] || {
    printf 'Usage: %s SUPER_LAYOUT_JSON RESCUE_RAW_EXT4 NEW_OUTPUT [RESCUE_COMPOSITION_JSON]\n' "${0##*/}" >&2
    exit 2
}
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
# shellcheck source=fastboot-singleboot-layout.sh
# shellcheck disable=SC1091
source "$root/src/image/fastboot-singleboot-layout.sh"
[[ -f $1 && ! -L $1 && -f $2 && ! -L $2 && ! -e $3 && ! -L $3 ]]
layout_file=$(realpath "$1")
rescue_input=$(realpath "$2")
output=$(realpath -m "$3")
for tool in lpmake lpdump lpunpack simg2img mkswap blkid e2fsck resize2fs e2label dumpe2fs jq sync fadvise; do
    command -v "$tool" >/dev/null
done
capacity=$(jq -er .super_bytes "$layout_file")
phase=$(jq -er .phase "$layout_file")
format=$(fastboot_super_format "$(jq -er .schema_version "$layout_file")")
layout=$(fastboot_super_layout "$capacity" "$phase" "$format")
group=$(jq -er .group.name <<< "$layout")
((capacity % 4096 == 0)) || {
    printf 'Super capacity must be aligned to the 4096-byte sparse block.\n' >&2
    exit 1
}
[[ $(jq -Sc . "$layout_file") == "$(jq -Sc . <<< "$layout")" ]] || {
    printf 'Layout differs from the capacity-derived contract.\n' >&2
    exit 1
}
[[ $(blkid -p -s TYPE -o value "$rescue_input") == ext4 ]]
swap_bytes=$(jq -er '.partitions[0].bytes' <<< "$layout")
rescue_bytes=$(jq -er '.partitions[1].bytes' <<< "$layout")
esp_bytes=$(jq -r '.partitions[2].bytes // 0' <<< "$layout")
usable=$(jq -er .usable_payload_bytes <<< "$layout")
(( $(stat -c %s "$rescue_input") <= rescue_bytes )) || {
    printf 'Rescue input exceeds the allocated logical partition.\n' >&2
    exit 1
}
parent=$(dirname "$output")
[[ -d $parent ]]
available=$(df -Pk "$parent" | awk 'NR==2 {print $4}')
free_inodes=$(df -Pi "$parent" | awk 'NR==2 {print $4}')
if [[ $free_inodes == 0 && $(stat -f -c '%T' "$parent") == btrfs ]]; then
    # Btrfs allocates inodes dynamically.
    free_inodes=64
fi
[[ $free_inodes =~ ^[0-9]+$ ]] && ((free_inodes >= 64))
# Raw source, sparse output and one-at-a-time decoder/extraction readback,
# conservatively charging full logical sizes even where holes save storage.
required_kib=$(((capacity * 4 + 2147483648 + 1023) / 1024))
if [[ ! $available =~ ^[0-9]+$ ]] || ((available < required_kib)); then
    printf 'Super assembly needs %s KiB free including a 2-GiB reserve.\n' "$required_kib" >&2
    exit 1
fi
mkdir -m700 "$output"
work=$(mktemp -d "$output/.work.XXXXXXXX")
cleanup() {
    local status=$?
    trap - EXIT
    if ((status != 0)); then
        for log in "$work/"*.log; do
            [[ ! -f $log ]] || tail -n 20 -- "$log" >&2
        done
    fi
    rm -rf -- "$work"
    if ((status != 0)); then rm -rf -- "$output"; fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
jq -M . <<< "$layout" > "$output/super-layout.json"
truncate -s "$swap_bytes" "$work/swap.raw"
mkswap --pagesize 4096 --label linux_swap "$work/swap.raw" > "$work/mkswap.log"
[[ $(blkid -p -s TYPE -o value "$work/swap.raw") == swap ]]
# Linux swap v1 last_page is a little-endian u32 at byte 1028. Read bytes
# explicitly so this check does not depend on the host's endianness.
read -r b0 b1 b2 b3 < <(od -An -v -j1028 -N4 -tu1 "$work/swap.raw")
last_page=$((b0 + (b1 << 8) + (b2 << 16) + (b3 << 24)))
(((last_page + 1) * 4096 == swap_bytes))
cp --reflink=auto --sparse=always -- "$rescue_input" "$work/rescue.raw"
e2fsck -fn "$work/rescue.raw" > "$work/rescue-check.log" 2>&1
truncate -s "$rescue_bytes" "$work/rescue.raw"
resize2fs "$work/rescue.raw" > "$work/rescue-resize.log" 2>&1
e2label "$work/rescue.raw" FEDORA_RESCUE
e2fsck -fn "$work/rescue.raw" >> "$work/rescue-check.log" 2>&1
[[ $(blkid -p -s LABEL -o value "$work/rescue.raw") == FEDORA_RESCUE ]]
dumpe2fs -h "$work/rescue.raw" > "$output/rescue-superblock.txt" 2>/dev/null
rescue_blocks=$(awk '/^Block count:/ {print $3}' "$output/rescue-superblock.txt")
rescue_block_size=$(awk '/^Block size:/ {print $3}' "$output/rescue-superblock.txt")
[[ $rescue_blocks =~ ^[1-9][0-9]*$ && $rescue_block_size == 4096 ]]
((rescue_blocks * rescue_block_size == rescue_bytes))
swap_hash=$(sha256sum "$work/swap.raw" | cut -d ' ' -f1)
rescue_hash=$(sha256sum "$work/rescue.raw" | cut -d ' ' -f1)
mapfile -t partitions < <(fastboot_super_partition_args <<< "$layout")
images=(--image "system_a=$work/swap.raw" --image "system_b=$work/rescue.raw")
esp_hash=''
if ((esp_bytes)); then
    truncate -s "$esp_bytes" "$work/esp.raw"
    mkfs.fat --invariant -F 32 -S 4096 -s 1 -n FEDORA_ESP "$work/esp.raw" > "$work/esp-format.log"
    esp_hash=$(sha256sum "$work/esp.raw" | cut -d ' ' -f1)
    images+=(--image "esp=$work/esp.raw")
fi
lpmake --device-size "$capacity" --super-name super --alignment 1048576 \
    --metadata-size 65536 --metadata-slots 3 --group "$group:$usable" \
    "${partitions[@]}" "${images[@]}" --sparse --output "$output/super.img"
[[ -f $output/super.img && ! -L $output/super.img ]]
simg2img "$output/super.img" "$work/readback.raw"
[[ $(stat -c %s "$work/readback.raw") == "$capacity" ]]
# Full-image hashing/decoding can fill a bounded worker's page cache. Flush
# only these owned files, then release their clean cache before metadata work.
# Never touch global drop_caches or another process's files.
for image in "$work/"*.raw "$output/super.img"; do
    sync "$image"
    fadvise --advice dontneed "$image"
done
bash "$root/src/image/inspect-fastboot-super.sh" --image "$capacity" "$work/readback.raw" "$phase" all "$format" > "$output/super-topology.json"
for slot in 0 1 2; do
    lpdump --json --slot="$slot" "$work/readback.raw" > "$output/lp-slot-$slot.json"
done
mkdir "$work/extracted"
lpunpack -p system_a "$work/readback.raw" "$work/extracted"
[[ $(sha256sum "$work/extracted/system_a.img" | cut -d ' ' -f1) == "$swap_hash" ]]
[[ $(blkid -p -s LABEL -o value "$work/extracted/system_a.img") == linux_swap ]]
rm -- "$work/extracted/system_a.img" "$work/swap.raw"
lpunpack -p system_b "$work/readback.raw" "$work/extracted"
[[ $(sha256sum "$work/extracted/system_b.img" | cut -d ' ' -f1) == "$rescue_hash" ]]
e2fsck -fn "$work/extracted/system_b.img" > "$output/rescue-filesystem-check.txt" 2>&1
if ((esp_bytes)); then
    lpunpack -p esp "$work/readback.raw" "$work/extracted"
    esp_image=$work/extracted/esp.img
    [[ $(stat -c %s "$esp_image") == "$esp_bytes" &&
       $(sha256sum "$esp_image" | cut -d ' ' -f1) == "$esp_hash" &&
       $(blkid -p -s TYPE -o value "$esp_image") == vfat &&
       $(blkid -p -s VERSION -o value "$esp_image") == FAT32 &&
       $(blkid -p -s LABEL -o value "$esp_image") == FEDORA_ESP ]]
    fsck.fat -nv "$esp_image" > "$output/esp-filesystem-check.txt"
fi
cp -- "$work/mkswap.log" "$output/mkswap.txt"
jq -M -n --arg hash "$(sha256sum "$output/super.img" | cut -d ' ' -f1)" \
    --arg swap "$swap_hash" --arg rescue "$rescue_hash" --arg esp "$esp_hash" --argjson layout "$layout" \
    '{schema_version:1,super_sparse_sha256:$hash,swap_raw_sha256:$swap,rescue_raw_sha256:$rescue,
      layout:$layout,liblp_three_slot_readback:true,independent_aosp_decode:true,
      both_logical_payloads_byte_matched:true,rescue_full_capacity:true,swap_full_capacity:true,
      container_assembled:true,installable_archive_created:false,
      rescue_os_qualified:false,secure_boot_qualified:false,device_write_executed:false} |
     if $esp=="" then . else
       . + {esp_raw_sha256:$esp,esp_fat32_readback_verified:true,all_logical_payloads_byte_matched:true}
     end' > "$output/super-composition.json"
if [[ $# == 4 ]];then
    bash "$root/scripts/verify-rescue-console.sh" "$work/extracted/system_b.img" "$4" "$output/rescue-console-readback.json" "$output/super-composition.json"
fi
(
    cd "$output"
    files=(super.img super-layout.json super-topology.json super-composition.json lp-slot-?.json)
    if ((esp_bytes)); then files+=(esp-filesystem-check.txt); fi
    sha256sum "${files[@]}" > SHA256SUMS
)
printf 'Constructed and decoded %s; verified each logical payload.\n' "$output/super.img"

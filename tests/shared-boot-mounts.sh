#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Exercise the shared boot filesystem and unit output on regular PC files.
set -euo pipefail
[[ $# == 1 ]]
labeler=$(realpath -e -- "$1")
"$labeler" supports-boot-context
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
source "$repo/src/public/shared-mount-generator.sh"
reject() {
    if "$@" >/dev/null; then
        printf 'Unexpectedly admitted %s\n' "$1" >&2
        return 1
    fi
}

uuid=ec577cab-78f3-45cb-9158-4bf738318b33
root=$work/root
mkdir -p "$root"/{boot/efi,etc/selinux/targeted/contexts/files,usr/lib/senemos/shared-boot}
printf '%s\n' "$uuid" > "$root/usr/lib/senemos/shared-boot/boot-filesystem.uuid"
printf 'Fedora loader fixture\n' > "$root/boot/loader.conf"
ln -s loader.conf "$root/boot/loader-current.conf"
policy=$root/etc/selinux/targeted/contexts/files/file_contexts
printf '/boot(/.*)? system_u:object_r:boot_t:s0\n' > "$policy"

bash "$repo/src/public/shared-boot-filesystem.sh" "$root" "$labeler" "$work/linux_boot.img"
simg2img "$work/linux_boot.img" "$work/boot-readback.raw"
debugfs -R 'cat /loader.conf' "$work/boot-readback.raw" | cmp - "$root/boot/loader.conf"
debugfs -R 'ea_list /loader.conf' "$work/boot-readback.raw" | grep -Fq 'system_u:object_r:boot_t:s0'
boot_filesystem_ready ext4 "$(blkid -p -o export "$work/boot-readback.raw")" "$uuid"
reject boot_filesystem_ready ext4 "$(blkid -p -o export "$work/boot-readback.raw")" 81eeaf2d-79a4-4206-b141-85eeb043d125

truncate -s 512M "$work/esp.raw"
mkfs.fat -F 32 -S 4096 -s 1 -n UKE_ESP "$work/esp.raw"
img2simg "$work/esp.raw" "$work/esp.img"
simg2img "$work/esp.img" "$work/esp-readback.raw"
cmp "$work/esp.raw" "$work/esp-readback.raw"
boot_filesystem_ready vfat "$(blkid -p -o export "$work/esp-readback.raw")"
reject boot_filesystem_ready vfat $'TYPE=vfat\nLABEL=UKE_ESP\nVERSION=FAT16'

shared_fedora_boot 'root=PARTLABEL=linux rw senemos.boot=shared-v1'
reject shared_fedora_boot 'root=PARTLABEL=userdata rw senemos.boot=shared-v1'
reject shared_fedora_boot 'root=PARTLABEL=linux rw'
reject shared_fedora_boot 'root=PARTLABEL=linux root=PARTLABEL=linux senemos.boot=shared-v1'
mkdir -p "$work/disk/sda2" "$work/disk/sda3" "$work/other/sdb1" "$work/units"
for part in "$work/disk/sda2" "$work/disk/sda3" "$work/other/sdb1"; do
    printf '1\n' > "$part/partition"
done
printf 'PARTNAME=linux_boot\n' > "$work/disk/sda2/uevent"
printf 'PARTNAME=esp\n' > "$work/disk/sda3/uevent"
printf 'PARTNAME=linux_boot\n' > "$work/other/sdb1/uevent"
mkdir -p "$work/minimal/sda1" "$work/minimal/sda2"
printf '1\n' > "$work/minimal/sda1/partition"
printf 'PARTNAME=linux\n' > "$work/minimal/sda1/uevent"
printf '2\n' > "$work/minimal/sda2/partition"
printf 'PARTNAME=uke_boot_state\n' > "$work/minimal/sda2/uevent"
reject optional_partition "$work/minimal" linux_boot
reject optional_partition "$work/minimal" esp
[[ -f $root/boot/loader.conf ]]
[[ $(optional_partition "$work/disk" linux_boot) == "$work/disk/sda2" ]]
printf 'PARTNAME=linux_boot\n' >> "$work/disk/sda3/uevent"
reject optional_partition "$work/disk" linux_boot
emit_mount "$work/units" boot.mount /dev/sda2 /boot ext4 defaults
emit_mount "$work/units" boot-efi.mount /dev/sda3 /boot/efi vfat umask=0077,nodev,nosuid,noexec
systemd-analyze verify "$work/units/boot.mount" "$work/units/boot-efi.mount"
printf 'Optional boot images, SELinux labels, same-disk lookup, UUID matching and mount units passed\n'

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Populate and independently read back a separate /boot image from the Fedora tree.
set -Eeuo pipefail
export LC_ALL=C
[[ $# == 3 && -d $1 && -x $2 && ! -e $3 && ! -L $3 ]]
root=$(realpath -e -- "$1")
labeler=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
policy=$root/etc/selinux/targeted/contexts/files/file_contexts
[[ -d $root/boot && ! -L $root/boot && -f $policy ]]
read -r uuid < "$root/usr/lib/senemos/shared-boot/boot-filesystem.uuid"
[[ $uuid =~ ^[a-f0-9]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ &&
   $uuid != 00000000-0000-0000-0000-000000000000 ]]
owner=$(stat -c '%u:%g' "$root/boot")
mode=$(stat -c '%a' "$root/boot")
[[ $owner =~ ^[0-9]+:[0-9]+$ && $mode =~ ^[0-7]{3,4}$ ]]

work=$(mktemp -d -- "${output}.boot.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
truncate -s 512M "$work/boot.raw"
mke2fs -q -F -t ext4 -b 4096 -L UKE_BOOT -U "$uuid" \
    -E "root_owner=$owner,root_perms=0$mode,lazy_itable_init=0,lazy_journal_init=0" \
    -d "$root/boot" "$work/boot.raw"
"$labeler" apply "$work/boot.raw" "$root/boot" "$policy" /boot
img2simg "$work/boot.raw" "$work/linux_boot.img"
simg2img "$work/linux_boot.img" "$work/readback.raw"
cmp "$work/boot.raw" "$work/readback.raw"
[[ $(blkid -p -s UUID -o value "$work/readback.raw") == "$uuid" &&
   $(blkid -p -s LABEL -o value "$work/readback.raw") == UKE_BOOT ]]
"$labeler" verify "$work/readback.raw" "$root/boot" "$policy" /boot
mkdir "$work/files"
(cd "$work"; debugfs -R 'rdump / files' readback.raw)
diff -qr --no-dereference --exclude=lost+found -- "$root/boot" "$work/files"
mv -T --no-clobber -- "$work/linux_boot.img" "$output"
[[ ! -e $work/linux_boot.img ]]

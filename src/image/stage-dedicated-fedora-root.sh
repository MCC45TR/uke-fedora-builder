#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare a regular ext4 image from an offline Fedora backup on the host.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 3 ]] || {
    printf 'Usage: %s OFFLINE_FEDORA_IMAGE LINUX_PARTITION_BYTES NEW_IMAGE\n' "${0##*/}" >&2
    exit 2
}
input=$1
capacity=$2
output=$3
[[ -f $input && ! -L $input && ! -e $output && ! -L $output ]]
[[ $capacity =~ ^[1-9][0-9]{0,17}$ ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
parent=$(dirname -- "$output")

exec {input_fd}< "$input"
flock -sn "$input_fd"
source=/proc/self/fd/$input_fd
[[ -f $source ]]
identity() { stat -Lc '%d|%i|%s|%y|%z' -- "$source"; }
original=$(identity)
probe() { blkid -p -s "$1" -o value -- "$2"; }
[[ $(probe TYPE "$source") == ext4 && $(probe LABEL "$source") == UKE_LINUX ]]
uuid=$(probe UUID "$source")
[[ -n $uuid ]]
geometry=$(dumpe2fs -h "$source" 2>/dev/null)
superblock_field() { awk -F ': *' -v field="$1" '$1 == field {print $2}' <<< "$geometry"; }
block_size=$(superblock_field 'Block size')
blocks=$(superblock_field 'Block count')
free_blocks=$(superblock_field 'Free blocks')
features=$(superblock_field 'Filesystem features')
if [[ $(superblock_field 'Filesystem state') != clean || " $features " == *' needs_recovery '* ]]; then
    printf 'The offline Fedora source must have a clean filesystem and journal\n' >&2
    exit 1
fi
[[ $block_size =~ ^(1024|2048|4096)$ && $blocks =~ ^[1-9][0-9]{0,11}$ && $free_blocks =~ ^[0-9]{1,12}$ ]]
((free_blocks < blocks && capacity % block_size == 0))
((capacity < blocks * block_size && blocks * block_size <= $(stat -Lc %s -- "$source")))

# Sparse copying can round scattered blocks up to the output filesystem's
# block size. Reserve room for relocation during resizing and host operation.
output_block=$(stat -fc %S -- "$parent")
((output_block >= block_size)) || output_block=$block_size
available=$(df -B1 --output=avail -- "$parent" | tail -n 1)
if ((available < (blocks - free_blocks) * output_block + capacity + 4294967296)); then
    printf 'Insufficient space for the sparse Fedora clone and resize\n' >&2
    exit 1
fi
e2fsck -fn "$source"

work=$(mktemp -d -- "$parent/.uke-fedora-root.XXXXXXXX")
root=$work/mount
image=$work/linux.ext4
cleanup() {
    if mountpoint -q -- "$root" && ! fusermount3 -u -- "$root"; then
        printf 'The staged clone is still mounted at %s\n' "$root" >&2
        return 1
    fi
    find "$work" -xdev -depth -delete
}
trap cleanup EXIT
mkdir -- "$root"
e2image -ra "$source" "$image"
[[ $(identity) == "$original" ]]
resize2fs "$image" "$((capacity / block_size))"
tune2fs -U random "$image"
[[ $(stat -c %s -- "$image") == "$capacity" && $(probe LABEL "$image") == UKE_LINUX ]]
new_uuid=$(probe UUID "$image")
[[ -n $new_uuid && $new_uuid != "$uuid" ]]

fuse2fs -o rw,fakeroot,nodev,nosuid,noexec "$image" "$root"
mountpoint -q -- "$root"
[[ -d $root/etc && ! -L $root/etc && -f $root/etc/fstab && ! -L $root/etc/fstab ]]
[[ $(stat -c %h -- "$root/etc/fstab") == 1 ]]
bash "$here/stage-dedicated-root-fstab.sh" "$root/etc/fstab" "$work/fstab"
# Write through the existing inode to retain ownership, mode and xattrs.
cat -- "$work/fstab" > "$root/etc/fstab"
sync -- "$root/etc/fstab"
fusermount3 -u -- "$root"

e2fsck -fn "$image"
debugfs -R 'cat /etc/fstab' "$image" | cmp - "$work/fstab"
[[ $(identity) == "$original" ]]
sync -- "$image"
ln -T -- "$image" "$output"

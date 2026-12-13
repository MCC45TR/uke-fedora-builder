#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Apply a verified graphics stage to the image producer's private vendor copy.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077

fail() { printf 'AxionOS graphics image: %s\n' "$*" >&2; exit 1; }
[[ $# == 4 && -f $1 && ! -L $1 && -d $2 && -f $3 && $4 =~ ^[0-9]{1,10}$ ]] ||
    fail 'expected SCRATCH_VENDOR_IMAGE GRAPHICS_STAGE FILE_CONTEXTS FILESYSTEM_EPOCH'
image=$(realpath -e -- "$1")
stage=$(realpath -e -- "$2")
contexts=$(realpath -e -- "$3")
here=$(dirname -- "$(realpath -e -- "$0")")
profile=$here/uke-2.9-20261123
work=$(mktemp -d -- "${image%/*}/.axion-graphics-image.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd "$work"

(cd "$stage"; sha256sum --check --strict --status SHA256SUMS) ||
    fail 'graphics staging inventory mismatch'
find "$stage/vendor" -type f -printf '%P\n' | sort > paths
awk '$2 ~ /^vendor\// {sub(/^vendor\//, "", $2); print $2}' "$stage/SHA256SUMS" |
    sort | cmp -s -- paths - || fail 'graphics stage contains unlisted files'
printf 'set_current_time @%s\n' "$4" > edits
: > removals
: > expected
mkdir input

read -r block_size free_blocks free_inodes < <(dumpe2fs -h "$image" 2>>debugfs.log |
    awk '/^Block size:/ {unit=$3} /^Free blocks:/ {blocks=$3}
         /^Free inodes:/ {inodes=$3} END {print unit, blocks, inodes}')
[[ $block_size =~ ^[1-9][0-9]*$ && $free_blocks =~ ^[0-9]+$ && $free_inodes =~ ^[0-9]+$ ]] ||
    fail 'cannot measure free space in vendor'
required_blocks=0
required_inodes=0

# The paths and original bytes are also checked against the filesystem copy.
while read -r hash path action; do
    name=${path#vendor/}
    rm -f original
    debugfs -R "dump /$name original" "$image" 2>>debugfs.log
    printf '%s  original\n' "$hash" | sha256sum --check --strict --status ||
        fail "unexpected original image file $path"
    [[ $action != keep ]] || continue
    debugfs -R "stat /$name" "$image" > inode 2>&1
    sectors=$(sed -nE 's/.*Links: 1 +Blockcount: ([0-9]+).*/\1/p' inode)
    [[ $sectors =~ ^[0-9]+$ ]] || fail "cannot size the original graphics file $path"
    free_blocks=$((free_blocks + sectors * 512 / block_size))
    free_inodes=$((free_inodes + 1))
    printf 'rm /%s\n' "$name" >> edits
    if [[ $action == remove ]]; then printf '%s\n' "$name" >> removals; fi
done < "$profile/native-graphics-stock-config.tsv"

# There are no destination directory creations in this overlay.
while IFS= read -r name; do
    [[ $name =~ ^(bin/hw|lib64|lib64/hw|etc/init|etc/vintf/manifest)/[a-zA-Z0-9_.+-]+$ ]] ||
        fail "unexpected graphics path $name"
    if ! grep -Fxq "rm /$name" edits; then
        debugfs -R "stat /$name" "$image" > inode 2>&1
        grep -Fq 'File not found' inode || fail "graphics file already exists in vendor: $name"
    fi
    file=input/${name//\//_}
    cp -- "$stage/vendor/$name" "$file"
    hash=$(awk -v path="vendor/$name" '$2 == path {print $1}' "$stage/SHA256SUMS")
    printf '%s  %s\n' "$hash" "$file" | sha256sum --check --strict --status ||
        fail "graphics stage changed during read: $name"
    bytes=$(stat -c %s "$file")
    required_blocks=$((required_blocks + (bytes + block_size - 1) / block_size))
    required_inodes=$((required_inodes + 1))
    mode=0644
    case $name in
        bin/hw/android.hardware.composer.hwc3-service.drm)
            type=hal_graphics_composer_default_exec; mode=0755 ;;
        bin/hw/android.hardware.graphics.allocator-service.minigbm)
            type=hal_graphics_allocator_default_exec; mode=0755 ;;
        lib64/hw/mapper.minigbm.so|lib64/hw/gralloc.minigbm.so|lib64/libminigbm_gralloc.so)
            type=same_process_hal_file ;;
        lib64/hw/vulkan.freedreno.so)
            [[ $bytes == 0 ]] || fail 'Vulkan bind destination must be empty'
            type=vendor_uke_vulkan_mountpoint_file ;;
        etc/init/*|etc/vintf/manifest/*) type=vendor_configs_file ;;
        lib64/*.so) type=vendor_file ;;
        *) fail "no file context for $name" ;;
    esac
    label=$(matchpathcon -n -f "$contexts" -m file "/vendor/$name")
    [[ $label == "u:object_r:$type:s0" ]] ||
        fail "unexpected file context for $name"
    printf '%s\0' "$label" > "$file.context"
    {
        printf 'write %s /%s\n' "$file" "$name"
        printf 'ea_set -f %s.context /%s security.selinux\n' "$file" "$name"
        printf 'set_inode_field /%s uid 0\nset_inode_field /%s gid 0\nset_inode_field /%s mode 010%s\n' \
            "$name" "$name" "$name" "$mode"
    } >> edits
    printf '%s\t%s\t%s\n' "$file" "$name" "$mode" >> expected
done < paths
[[ -s expected ]]
(( required_blocks <= free_blocks && required_inodes <= free_inodes )) ||
    fail "graphics files need $required_blocks blocks and $required_inodes inodes. Vendor has $free_blocks blocks and $free_inodes inodes after removing the old files."

debugfs -w -f edits "$image" >>debugfs.log 2>&1
while IFS=$'\t' read -r file name mode; do
    rm -f readback readback.context
    debugfs -R "dump /$name readback" "$image" 2>>debugfs.log
    debugfs -R "ea_get -f readback.context /$name security.selinux" "$image" 2>>debugfs.log
    debugfs -R "stat /$name" "$image" > inode 2>&1
    cmp -s "$file" readback && cmp -s "$file.context" readback.context &&
        grep -Eq "Type: regular +Mode: +$mode " inode &&
        grep -Eq "User: +0 +Group: +0 " inode || fail "graphics image readback failed for $name"
done < expected
while IFS= read -r name; do
    debugfs -R "stat /$name" "$image" > inode 2>&1
    grep -Fq 'File not found' inode || fail "stock graphics file remains: $name"
done < removals

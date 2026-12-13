#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Read the published members back against the Fedora root and the verified
# shared-boot inputs. This is a packaging check, separate from AVB admission.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 6 && -f $1 && -s $2 && -s $3 && $4 =~ ^[0-9a-f]{64}$ && $5 =~ ^[0-9a-f]{64}$ && $6 =~ ^[1-9][0-9]{0,9}$ ]]
archive=$(realpath -e -- "$1")
kernel=$(realpath -e -- "$2")
signed=$(realpath -e -- "$3")
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
cd "$work"
digest() { sha256sum < "$1" | cut -d ' ' -f1; }
image_sha=$(digest "$kernel")
image_bytes=$(stat -c %s "$kernel")
(( image_bytes >= 64 && image_bytes <= 100663296-4096 ))
[[ $(od -An -tx1 -j56 -N4 "$kernel" | tr -d ' \n') == 41524d64 ]]
unzip -Z -1 "$archive" > members
read_member() {
    [[ $(grep -Fxc "$1" members) == 1 ]] || return 1
    unzip -p "$archive" "$1" | head -c "$(($2+1))"
}
read_member manifest.json 1048576 > manifest
read_member shared-android-cohort.json 32768 > cohort
[[ $(stat -c %s manifest) -le 1048576 && $(stat -c %s cohort) -le 32768 && $(digest cohort) == "$4" ]]
jq -se --slurpfile m "$signed" --slurpfile c cohort --arg pin "$4" --arg root "$5" --arg image "$image_sha" '
    length==1 and ($m|length)==1 and ($c|length)==1 and
    ($c[0] as $a | $m[0] as $k | .[0] |
        .shared_install_assets.receipt=="shared-android-cohort.json" and
        .shared_install_assets.receipt_sha256==$pin and
        .shared_install_assets.boot=="shared-boot.img" and .shared_install_assets.fedora_root=="userdata.img" and
        .images["userdata.img"].sha256==$root and .images["boot.img"].sha256==.boot_sha256 and
        $a.profile_id=="axionos-2.9-20261208-gms-uke" and $a.profile_id==$k.android_bootstrap.profile_id and
        $a.release_id==$k.release_id and $a.common_image_sha256==$image and $k.boot.kernel_sha256==$image and
        $a.images["boot.img"]==$k.boot.boot_sha256 and $a.images["boot.img"]==.images["shared-boot.img"].sha256 and
        $a.module_inventory_sha256==$k.module_inventory_sha256 and
        $a.module_certificate_sha256==$k.module_certificate_sha256)
' manifest >/dev/null
for file in boot.img shared-boot.img; do
    read_member "$file" 100663296 > boot
    [[ $(stat -c %s boot) == 100663296 && $(head -c 8 boot) == 'ANDROID!' ]]
    jq -e --arg file "$file" --arg sha "$(digest boot)" '
        .images[$file] | .stored_bytes==100663296 and .sha256==$sha' manifest >/dev/null
    read -r bytes ramdisk os header r1 r2 r3 r4 version < <(od --endian=little -An -tu4 -w36 -j8 -N36 boot)
    [[ $bytes == "$image_bytes" && $header == 1584 && $version == 4 && $ramdisk == 0 &&
       $os =~ ^[0-9]+$ && $r1 == 0 && $r2 == 0 && $r3 == 0 && $r4 == 0 ]]
    cmp -n "$image_bytes" "$kernel" boot 0 4096
    sha=$(dd if=boot bs=64K skip=4096 count="$image_bytes" iflag=skip_bytes,count_bytes status=none |
        sha256sum | cut -d ' ' -f1)
    [[ $sha == "$image_sha" ]]
    printf '%s Image SHA-256 %s\n' "$file" "$sha"
done
# Stream the sparse root. Its independently checked digest binds the ZIP to
# the exact desktop filesystem from which the reference vmlinuz was read.
size=$(jq -er '.images["userdata.img"].stored_bytes | select(type=="number" and .==floor and .>0 and .<=9663676416)' manifest)
[[ $size == "$6" ]]
root_sha=$(read_member userdata.img "$size" | sha256sum | cut -d ' ' -f1)
[[ $root_sha == "$5" ]]

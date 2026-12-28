#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=src/image/googlebookos-logical-images.sh
source "$root/googlebookos-logical-images.sh"

fail() { printf 'GooglebookOS vendor image: %s\n' "$*" >&2; exit 1; }

[[ $# == 6 ]] || fail "usage: ${0##*/} BASE_VENDOR VERIFIED_BASE_SHA256 PLATFORM_FILE_CONTEXTS VENDOR_OVERLAY SIGNING_KEY NEW_VENDOR_IMG"
[[ -f $1 && ! -L $1 && $2 =~ ^[0-9a-f]{64}$ && -s $3 && -f $3 &&
   -d $4 && ! -L $4 && -f $5 && ! -L $5 && ! -e $6 && ! -L $6 ]] || fail 'invalid input or output path'
base=$(realpath -e -- "$1")
base_hash=$2
platform=$(realpath -e -- "$3")
overlay=$(realpath -e -- "$4")
key=$(realpath -e -- "$5")
output=$(realpath -m -- "$6")
parent=${output%/*}
[[ -d $parent ]] || fail 'output parent is missing'
[[ $output != "$overlay"/* ]] || fail 'place the output outside the overlay'
[[ $(sha256sum -- "$base" | cut -d ' ' -f1) == "$base_hash" ]] || fail 'base SHA-256 mismatch'
googlebookos_logical_hashtree "$base" vendor || fail 'expected a raw AVB vendor EROFS image'
avbtool verify_image --image "$base" >/dev/null
fec=$(avbtool info_image --image "$base" | awk '/^      FEC num roots:/ {print $NF}')
[[ $fec =~ ^(0|[1-9][0-9]*)$ ]] || fail 'invalid base FEC geometry'
capacity=$(stat -c %s -- "$base")
overlay_bytes=$(du -sb -- "$overlay" | cut -f1)
available=$(df -B1 --output=avail -- "$parent" | tail -n1)
(( available >= 3 * capacity + overlay_bytes + 1073741824 )) || fail 'insufficient build and operating space'

work=$(mktemp -d -- "$parent/.gbos-vendor.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
find "$overlay" -mindepth 1 ! -type f ! -type d -print -quit > "$work/special"
[[ ! -s $work/special ]] || fail 'the overlay can contain only regular files and directories'
find "$overlay" -type f -print0 | sort -z > "$work/members"
[[ -s $work/members ]] || fail 'the overlay has no files'
find "$overlay" -mindepth 1 -type d -print0 | sort -z > "$work/directories"

fakeroot -- bash -Eeuo pipefail -s -- "$base" "$platform" "$overlay" "$work" <<'BUILD'
fail() { printf 'GooglebookOS vendor image: %s\n' "$*" >&2; exit 1; }
base=$1 platform=$2 overlay=$3 work=$4
tree=$work/tree
fsck.erofs --xattrs --preserve --extract="$tree" "$base"
[[ -f $tree/etc/selinux/vendor_file_contexts ]] || fail 'base vendor file contexts are missing'
contexts=$tree/etc/selinux/vendor_file_contexts
if [[ -f $overlay/etc/selinux/vendor_file_contexts ]]; then
    contexts=$overlay/etc/selinux/vendor_file_contexts
fi

attributes() {
    getfattr --absolute-names -d -m - -- "$1" | sed '/^# file:/d; /^$/d' | sort
}
label_new_path() {
    local path=$1 member=$2 label hex
    label=$(matchpathcon -n -f "$contexts" "/vendor/$member")
    if [[ $label == '<<none>>' ]]; then
        label=$(matchpathcon -n -f "$platform" "/vendor/$member")
    fi
    [[ $label == u:object_r:*:s0 ]] || fail "no SELinux label for $member"
    hex=$(printf '%s\0' "$label" | od -An -v -tx1 | tr -d ' \n')
    setfattr -n security.selinux -v "0x$hex" "$path"
}

: > "$work/new-directories"
while IFS= read -r -d '' source; do
    member=${source#"$overlay"/}
    [[ $member =~ ^[A-Za-z0-9_.@+-]+(/[A-Za-z0-9_.@+-]+)*$ ]] || fail "unsupported path $member"
    target=$tree/$member
    destination=$(realpath -e -- "${target%/*}")
    [[ $destination == "${target%/*}" && ! -L $target ]] || fail "unsafe destination $member"
    if [[ -e $target ]]; then
        [[ -d $target ]] || fail "expected a directory at $member"
        continue
    fi
    install -d -m 755 -o 0 -g 0 -- "$target"
    label_new_path "$target" "$member"
    printf '%s\0' "$member" >> "$work/new-directories"
done < "$work/directories"

while IFS= read -r -d '' source; do
    member=${source#"$overlay"/}
    [[ $member =~ ^[A-Za-z0-9_.@+-]+(/[A-Za-z0-9_.@+-]+)*$ ]] || fail "unsupported path $member"
    target=$tree/$member
    destination=$(realpath -e -- "${target%/*}")
    [[ $destination == "${target%/*}" && -d $destination && ! -L $target ]] || fail "unsafe destination $member"
    edit=$work/edited-file
    if [[ -e $target ]]; then
        [[ -f $target ]] || fail "expected a regular file at $member"
        read -r mode uid gid < <(stat -c '%a %u %g' -- "$target")
        label=$(getfattr --absolute-names -n security.selinux --only-values -- "$target" | tr -d '\0')
        [[ $label == u:object_r:*:s0 ]] || fail "invalid base SELinux label for $member"
        install -m "$mode" -o "$uid" -g "$gid" -- "$source" "$edit"
        {
            printf '# file: edited-file\n'
            attributes "$target"
        } > "$work/restore-xattrs"
        (cd -- "$work"; setfattr -P -h --restore=restore-xattrs)
        touch -r "$target" "$edit"
        cmp -s <(attributes "$target") <(attributes "$edit") || fail "failed to retain attributes for $member"
    else
        mode=644 gid=0
        if [[ $member == bin/* ]]; then mode=755; gid=2000; fi
        install -m "$mode" -o 0 -g "$gid" -- "$source" "$edit"
        label_new_path "$edit" "$member"
    fi
    mv -T -- "$edit" "$target"
done < "$work/members"

mkfs.erofs --workers=3 --preserve-mtime -z lz4hc,level=9 -C65536 "$work/vendor.img" "$tree" >/dev/null
fsck.erofs "$work/vendor.img"
while IFS= read -r -d '' source; do
    member=${source#"$overlay"/}
    target=$tree/$member
    readback=$work/readback-file
    fsck.erofs --xattrs --preserve --path="/$member" --extract="$readback" "$work/vendor.img"
    cmp -s -- "$source" "$readback" &&
        [[ $(stat -c '%a %u %g' -- "$target") == "$(stat -c '%a %u %g' -- "$readback")" ]] &&
        cmp -s <(attributes "$target") <(attributes "$readback") || fail "EROFS readback differs for $member"
    rm -- "$readback"
done < "$work/members"
while IFS= read -r -d '' member; do
    target=$tree/$member
    readback=$work/readback-directory
    fsck.erofs --xattrs --preserve --path="/$member" --extract="$readback" "$work/vendor.img"
    [[ $(stat -c '%a %u %g' -- "$target") == "$(stat -c '%a %u %g' -- "$readback")" ]] &&
        cmp -s <(attributes "$target") <(attributes "$readback") || fail "EROFS readback differs for $member"
    find "$readback" -depth -delete
done < "$work/new-directories"
BUILD

if [[ $fec == 0 ]]; then
    fec_args=(--do_not_generate_fec)
else
    fec_args=(--fec_num_roots "$fec")
fi
avbtool add_hashtree_footer --image "$work/vendor.img" --partition_name vendor --partition_size "$capacity" \
    --algorithm SHA256_RSA4096 --key "$key" --hash_algorithm sha256 "${fec_args[@]}"
[[ $(stat -c %s -- "$work/vendor.img") == "$capacity" ]] || fail 'unexpected vendor image size'
googlebookos_logical_hashtree "$work/vendor.img" vendor || fail 'invalid rebuilt vendor hashtree'
avbtool verify_image --image "$work/vendor.img" --key "$key"
[[ $(sha256sum -- "$base" | cut -d ' ' -f1) == "$base_hash" ]] || fail 'the base changed during the build'
mv -nT -- "$work/vendor.img" "$output"
[[ ! -e $work/vendor.img ]] || fail 'output appeared during the build'
sha256sum -- "$output"

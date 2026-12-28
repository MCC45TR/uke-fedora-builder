#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=src/image/googlebookos-logical-images.sh
source "$root/googlebookos-logical-images.sh"

fail() { printf 'GooglebookOS vbmeta: %s\n' "$*" >&2; exit 1; }

[[ $# == 6 ]] || fail "usage: ${0##*/} GEOMETRY_JSON BOOT_PAYLOADS LOGICAL_IMAGES SIGNING_KEY ROLLBACK_INDEX NEW_OUTPUT_DIR"
[[ -f $1 && ! -L $1 && -d $2 && ! -L $2 && -d $3 && ! -L $3 &&
   -f $4 && ! -L $4 && ! -e $6 && ! -L $6 ]] || fail 'expected regular inputs and a new output directory'
geometry=$(realpath -e -- "$1")
boot=$(realpath -e -- "$2")
logical=$(realpath -e -- "$3")
key=$(realpath -e -- "$4")
rollback=$5
output=$(realpath -m -- "$6")
parent=${output%/*}
[[ -d $parent && $rollback =~ ^(0|[1-9][0-9]{0,17})$ ]] || fail 'invalid output parent or rollback index'

capacity_for_slots() {
    jq -er --arg name "$1" 'select(.product=="uke") |
        [.partitions[$name+"_a"],.partitions[$name+"_b"]] |
        select(all(.[]; type=="number" and .==floor and .>0 and .<=2199023255552)) | min' "$geometry"
}

work=$(mktemp -d -- "$parent/.gbos-vbmeta.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/output" "$work/verify"
args=()
for part in boot init_boot vendor_boot dtbo; do
    path=$boot/$part.img
    [[ -s $path && -f $path && ! -L $path ]] || fail "missing regular payload $part.img"
    capacity=$(capacity_for_slots "$part")
    ((capacity % 4096 == 0)) || fail "unaligned destination for $part.img"
    cp --reflink=auto -- "$path" "$work/verify/$part.img"
    avbtool add_hash_footer --image "$work/verify/$part.img" --partition_name "$part" \
        --partition_size "$capacity" --do_not_append_vbmeta_image --output_vbmeta_image "$work/$part.avb"
    cmp -s -- "$path" "$work/verify/$part.img" || fail "expected unfooted payload $part.img"
    args+=(--include_descriptors_from_image "$work/$part.avb")
done
for part in "${googlebookos_logical_partitions[@]}"; do
    path=$logical/$part.img
    googlebookos_logical_hashtree "$path" "$part" || fail "invalid EROFS/AVB payload $part.img"
    ln -s -- "$path" "$work/verify/$part.img"
    args+=(--include_descriptors_from_image "$path")
done

vbmeta=$work/verify/vbmeta.img
avbtool make_vbmeta_image --algorithm SHA256_RSA4096 --key "$key" --rollback_index "$rollback" \
    --padding_size 4096 "${args[@]}" --output "$vbmeta"
capacity=$(capacity_for_slots vbmeta)
(( $(stat -c %s -- "$vbmeta") <= capacity )) || fail 'vbmeta exceeds a destination slot'
avbtool info_image --image "$vbmeta" > "$work/avb.txt"
[[ $(grep -c '^    Hash descriptor:$' "$work/avb.txt") == 4 &&
   $(grep -c '^    Hashtree descriptor:$' "$work/avb.txt") == "${#googlebookos_logical_partitions[@]}" &&
   $(sed -n 's/^Flags: *//p' "$work/avb.txt") == 0 ]] || fail 'unexpected vbmeta descriptor set'
avbtool verify_image --image "$vbmeta" --key "$key"
avbtool calculate_vbmeta_digest --image "$vbmeta" --hash_algorithm sha256 > "$work/output/vbmeta.digest"
avbtool extract_public_key --key "$key" --output "$work/output/root.avbpubkey"
mv -- "$vbmeta" "$work/output/vbmeta.img"
(cd -- "$work/output"; sha256sum vbmeta.img vbmeta.digest root.avbpubkey > SHA256SUMS)
mv -nT -- "$work/output" "$output"
[[ ! -d $work/output ]] || fail 'output directory appeared during the build'
printf 'Verified GooglebookOS vbmeta for both Uke slots in %s.\n' "$output"

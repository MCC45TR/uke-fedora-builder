#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=src/image/googlebookos-logical-images.sh
source "$root/googlebookos-logical-images.sh"

fail() { printf 'GooglebookOS super: %s\n' "$*" >&2; exit 1; }

[[ $# == 4 ]] || fail "usage: ${0##*/} GEOMETRY_JSON LOGICAL_IMAGES SNAPSHOT_RESERVE_BYTES NEW_OUTPUT_DIR"
[[ -f $1 && ! -L $1 && -d $2 && ! -L $2 && ! -e $4 && ! -L $4 ]] || fail 'expected regular inputs and a new output directory'
geometry=$(realpath -e -- "$1")
images=$(realpath -e -- "$2")
reserve=$3
output=$(realpath -m -- "$4")
parent=${output%/*}
[[ -d $parent && $reserve =~ ^(0|[1-9][0-9]{0,12})$ ]] || fail 'invalid output parent or reserve'
capacity=$(jq -er 'select(.product=="uke") | .partitions.super |
    select(type=="number" and .==floor and .>0 and .<=2199023255552)' "$geometry")

# The existing Uke super format uses 4 KiB blocks, 1 MiB alignment and
# three primary/backup liblp metadata slots.
block=4096
alignment=1048576
metadata=65536
slots=3
prefix=$((4096 + 2 * 4096 + 2 * metadata * slots))
prefix=$(((prefix + alignment - 1) / alignment * alignment))
((capacity % block == 0 && reserve <= capacity && reserve % block == 0)) || fail 'super and reserve must use 4 KiB units'

declare -A sizes digests
slot_payload=0
slot_span=0
max_file=0
for part in "${googlebookos_logical_partitions[@]}"; do
    path=$images/$part.img
    [[ -f $path && ! -L $path ]] || fail "missing regular input $part.img"
    bytes=$(stat -c %s -- "$path")
    ((bytes >= block && bytes <= capacity && bytes % block == 0)) || fail "invalid extent for $part.img"
    sizes[$part]=$bytes
    slot_payload=$((slot_payload + bytes))
    slot_span=$((slot_span + (bytes + alignment - 1) / alignment * alignment))
    ((max_file >= bytes)) || max_file=$bytes
done
headroom=$((capacity - prefix - 2 * slot_span))
((headroom >= reserve)) || fail "both initial slots leave $headroom bytes for a $reserve-byte reserve"
# Allow for the sparse image, its expanded readback and one extracted volume.
available=$(df -B1 --output=avail -- "$parent" | tail -n1)
((available >= capacity + 2 * slot_payload + max_file + 1073741824)) || fail 'insufficient build and operating space'

work=$(mktemp -d -- "$parent/.gbos-super.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/output" "$work/readback"
for part in "${googlebookos_logical_partitions[@]}"; do
    path=$images/$part.img
    googlebookos_logical_hashtree "$path" "$part" || fail "invalid EROFS/AVB payload $part.img"
    avbtool verify_image --image "$path" > "$work/verify.log"
    digests[$part]=$(sha256sum < "$path" | cut -d' ' -f1)
done

args=(--device-size "$capacity" --block-size "$block" --alignment "$alignment"
      --metadata-size "$metadata" --metadata-slots "$slots" --virtual-ab --sparse)
for suffix in a b; do
    group=google_dynamic_partitions_$suffix
    args+=(--group "$group:$slot_payload")
    for part in "${googlebookos_logical_partitions[@]}"; do
        name=${part}_$suffix
        args+=(--partition "$name:readonly:${sizes[$part]}:$group" --image "$name=$images/$part.img")
        jq -nc --arg name "$name" --arg group "$group" --argjson bytes "${sizes[$part]}" \
            --arg sha256 "${digests[$part]}" '{$name,$group,$bytes,$sha256}'
    done
done > "$work/expected.jsonl"

lpmake "${args[@]}" --output "$work/output/super.img"
simg2img "$work/output/super.img" "$work/super.raw"
[[ $(stat -c %s -- "$work/super.raw") == "$capacity" ]] || fail 'expanded size differs from Uke geometry'
for ((slot=0; slot<slots; slot++)); do
    lpdump --slot="$slot" -j "$work/super.raw" > "$work/layout.json"
    jq -e --slurpfile expected "$work/expected.jsonl" --arg capacity "$capacity" \
        --arg group_size "$slot_payload" --arg block "$block" --arg alignment "$alignment" '
        .block_devices == [{name:"super",size:$capacity,block_size:$block,alignment:$alignment}] and
        ([.groups[] | select(.name!="default")] | sort_by(.name)) ==
            [{name:"google_dynamic_partitions_a",maximum_size:$group_size},
             {name:"google_dynamic_partitions_b",maximum_size:$group_size}] and
        ([.partitions[] | select(.is_dynamic) | {name,group:.group_name,bytes:(.size|tonumber)}] | sort_by(.name)) ==
            ([$expected[] | {name,group,bytes}] | sort_by(.name)) and
        (.partitions|length)==($expected|length)' "$work/layout.json" >/dev/null || fail "liblp readback mismatch in slot $slot"
    lpdump --slot="$slot" "$work/super.raw" | sed '1{/^Slot [0-9][0-9]*:$/d;}' > "$work/layout-$slot.txt"
    grep -Fxq 'Header flags: virtual_ab_device' "$work/layout-$slot.txt" || fail "Virtual A/B flag missing in slot $slot"
    (( $(grep -c '^  Attributes: readonly$' "$work/layout-$slot.txt") == 2 * ${#googlebookos_logical_partitions[@]} )) ||
        fail "unexpected partition attributes in slot $slot"
    cmp -s "$work/layout-0.txt" "$work/layout-$slot.txt" || fail "extent layout differs in slot $slot"
done

for suffix in a b; do
    for part in "${googlebookos_logical_partitions[@]}"; do
        name=${part}_$suffix
        lpunpack -p "$name" "$work/super.raw" "$work/readback" > "$work/unpack.log" 2>&1
        [[ $(sha256sum < "$work/readback/$name.img" | cut -d' ' -f1) == "${digests[$part]}" ]] || fail "packed payload mismatch for $name"
        rm -- "$work/readback/$name.img"
    done
done

jq -n --slurpfile partitions "$work/expected.jsonl" --argjson capacity "$capacity" \
    --argjson reserve "$reserve" --argjson headroom "$headroom" --argjson slots "$slots" \
    --argjson alignment "$alignment" --argjson group_size "$slot_payload" '
    {schema_version:1,product:"uke",super_bytes:$capacity,virtual_ab:true,metadata_slots:$slots,
     alignment_bytes:$alignment,group_bytes:$group_size,initial_slots:["a","b"],
     snapshot_reserve_bytes:$reserve,unallocated_bytes_at_least:$headroom,partitions:$partitions}' \
    > "$work/output/super-layout.json"
(cd -- "$work/output"; sha256sum super.img super-layout.json > SHA256SUMS)
mv -nT -- "$work/output" "$output"
[[ ! -d $work/output ]] || fail 'output directory appeared during the build'
printf 'Verified GooglebookOS super for both initial slots in %s.\n' "$output"

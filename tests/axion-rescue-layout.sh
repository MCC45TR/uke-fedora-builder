#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
inspect=$repo/src/image/inspect-axion-rescue-layout.sh
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
cd -- "$work"

rescue=16777216
capacity=134217728
rescue_partition=fedora_rescue:readonly:$rescue:senemos_recovery
system_a=system_a:readonly:8388608:xiaomi_dynamic_partitions_a
system_b=system_b:readonly:0:xiaomi_dynamic_partitions_b
make_image() {
    local output=$1; shift
    lpmake --metadata-size 65536 --metadata-slots 3 --device-size "$capacity" --virtual-ab \
        --group xiaomi_dynamic_partitions_a:67108864 --group xiaomi_dynamic_partitions_b:67108864 \
        --group "senemos_recovery:$rescue" --sparse --force-full-image --output "$output.sparse" "$@" \
        > "$output.log" 2>&1
    simg2img "$output.sparse" "$output"
}
copy_prefix() {
    dd if="$1" of="$2" bs=1M count=1 status=none
    truncate -s "$capacity" "$2"
}
reject() {
    if bash "$inspect" --image "$1" "${2:-$rescue}" > rejected.json 2> rejected.log; then
        printf 'Unexpected rescue layout acceptance for %s\n' "$1" >&2
        exit 1
    fi
    [[ ! -s rejected.json ]]
}

make_image base --partition "$rescue_partition" --partition "$system_a" --partition "$system_b"
bash "$inspect" --image base "$rescue" > accepted.json
jq -e '.mapping=={start_sector:2048,sectors:32768} and
       (.verified_metadata_copies|length)==6 and (.rescue_payload_authenticated|not)' accepted.json >/dev/null
reject base "$((rescue + 4096))"
reject base.sparse
make_image writable --partition "fedora_rescue:none:$rescue:senemos_recovery" \
    --partition "$system_a" --partition "$system_b"
reject writable
make_image no_rescue --partition "$system_a" --partition "$system_b"
reject no_rescue

# The first three 4-KiB blocks are reserved and geometry copies. Each
# copy of a metadata slot occupies the next 16 blocks in this fixture.
slot_one_primary=$((3 + 16))
slot_one_backup=$((3 + 3 * 16 + 16))
copy_prefix base torn_primary
dd if=/dev/zero of=torn_primary bs=4096 seek="$slot_one_primary" count=16 conv=notrunc status=none
bash "$inspect" --image torn_primary "$rescue" > fallback.json
jq -e '.mapping=={start_sector:2048,sectors:32768} and
       (.verified_metadata_copies|index("primary:1")|not) and
       (.verified_metadata_copies|index("backup:1")!=null)' fallback.json >/dev/null
dd if=/dev/zero of=torn_primary bs=4096 seek="$slot_one_backup" count=16 conv=notrunc status=none
reject torn_primary

make_image android_changed --partition "$rescue_partition" \
    --partition 'system_a:readonly:12582912:xiaomi_dynamic_partitions_a' --partition "$system_b"
copy_prefix base slot_changed
dd if=android_changed of=slot_changed bs=4096 skip="$slot_one_primary" seek="$slot_one_primary" \
    count=16 conv=notrunc status=none
bash "$inspect" --image slot_changed "$rescue" | jq -e '(.verified_metadata_copies|length)==6' >/dev/null

make_image rescue_moved --partition "$system_a" --partition "$system_b" --partition "$rescue_partition"
copy_prefix base backup_moved
dd if=rescue_moved of=backup_moved bs=4096 skip="$slot_one_backup" seek="$slot_one_backup" \
    count=16 conv=notrunc status=none
reject backup_moved
grep -Fq 'rescue extent changes between metadata copies' rejected.log

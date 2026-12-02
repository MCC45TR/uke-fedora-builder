#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
inspect=$repo/src/image/inspect-axion-rescue-layout.sh
[[ $# == 0 || ( $# == 1 && -x $1 ) ]]
native=
if [[ $# == 1 ]]; then native=$(realpath -e "$1"); fi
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
    if [[ -n $native ]]; then
        local status=0
        "$native" "$1" "${2:-$rescue}" > native-rejected.json 2> native-rejected.log || status=$?
        [[ $status == 1 && ! -s native-rejected.json ]]
        grep -Fxq UKE_AXION_RESCUE_LAYOUT_REJECTED native-rejected.log
    fi
}
accept() {
    local result
    result=$(bash "$inspect" --image "$1" "$rescue")
    if [[ -n $native ]]; then
        diff -u <(jq -S .mapping <<< "$result") <("$native" "$1" "$rescue" | jq -S .)
    fi
    printf '%s\n' "$result"
}

make_image base --partition "$rescue_partition" --partition "$system_a" --partition "$system_b"
accept base > accepted.json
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
accept torn_primary > fallback.json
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
accept slot_changed | jq -e '(.verified_metadata_copies|length)==6' >/dev/null

make_image rescue_moved --partition "$system_a" --partition "$system_b" --partition "$rescue_partition"
copy_prefix base backup_moved
dd if=rescue_moved of=backup_moved bs=4096 skip="$slot_one_backup" seek="$slot_one_backup" \
    count=16 conv=notrunc status=none
reject backup_moved
grep -Fq 'rescue extent changes between metadata copies' rejected.log

if [[ -n $native ]]; then
    axion_image=base
    rescue=$((1024 * 1024 * 1024))
    swap=$((8 * 1024 * 1024 * 1024))
    esp=$((512 * 1024 * 1024))
    boot=$((64 * 1024 * 1024))
    capacity=$((1024 * 1024 + swap + esp + boot + rescue))
    fedora_swap=system_a:none:$swap:fedora_volumes
    fedora_esp=fedora_esp:none:$esp:fedora_volumes
    fedora_boot=fedora_boot:none:$boot:fedora_volumes
    fedora_rescue=fedora_rescue:readonly:$rescue:fedora_volumes

    make_fedora() {
        local output=$1; shift
        lpmake --metadata-size 65536 --metadata-slots 3 --device-size "$capacity" \
            --group "fedora_volumes:$((capacity - 1024 * 1024))" --sparse --force-full-image \
            --output "$output.sparse" "$@" > "$output.log" 2>&1
        simg2img "$output.sparse" "$output"
    }

    accept_fedora() {
        "$native" --fedora "$1" "$rescue" |
            jq -e --argjson start "$(((capacity - rescue) / 512))" --argjson sectors "$((rescue / 512))" \
                '. == {start_sector:$start,sectors:$sectors}' >/dev/null
    }

    reject_fedora() {
        local status=0
        "$native" --fedora "$1" "${2:-$rescue}" > rejected-fedora.json 2> rejected-fedora.log || status=$?
        [[ $status == 1 && ! -s rejected-fedora.json ]]
        grep -Fxq UKE_FEDORA_RESCUE_LAYOUT_REJECTED rejected-fedora.log
    }

    install_metadata_copy() {
        dd if="$1" of="$2" bs=4096 skip="$3" seek="$3" count=16 conv=notrunc status=none
    }

    make_fedora fedora --partition "$fedora_swap" --partition "$fedora_esp" --partition "$fedora_boot" \
        --partition "$fedora_rescue"
    accept_fedora fedora
    reject_fedora fedora "$((rescue + 1024 * 1024))"
    reject_fedora "$axion_image"
    status=0
    "$native" fedora "$rescue" > rejected-axion.json 2> rejected-axion.log || status=$?
    [[ $status == 1 && ! -s rejected-axion.json ]]
    grep -Fxq UKE_AXION_RESCUE_LAYOUT_REJECTED rejected-axion.log

    copy_prefix fedora fedora_torn
    dd if=/dev/zero of=fedora_torn bs=4096 seek="$slot_one_primary" count=16 conv=notrunc status=none
    accept_fedora fedora_torn
    dd if=/dev/zero of=fedora_torn bs=4096 seek="$slot_one_backup" count=16 conv=notrunc status=none
    reject_fedora fedora_torn

    make_fedora fedora_old --partition "$fedora_swap" --partition "$fedora_esp" \
        --partition "fedora_boot:none:$((boot + rescue)):fedora_volumes"
    reject_fedora fedora_old
    copy_prefix fedora fedora_mixed
    install_metadata_copy fedora_old fedora_mixed "$slot_one_backup"
    reject_fedora fedora_mixed
    copy_prefix fedora fedora_mixed_primary
    install_metadata_copy fedora_old fedora_mixed_primary "$slot_one_primary"
    reject_fedora fedora_mixed_primary

    make_fedora fedora_reordered --partition "$fedora_swap" --partition "$fedora_esp" \
        --partition "$fedora_rescue" --partition "$fedora_boot"
    reject_fedora fedora_reordered
    make_fedora fedora_foreign --virtual-ab --partition "$fedora_swap" --partition "$fedora_esp" \
        --partition "$fedora_boot" --partition "$fedora_rescue"
    reject_fedora fedora_foreign
    make_fedora fedora_writable --partition "$fedora_swap" --partition "$fedora_esp" \
        --partition "$fedora_boot" --partition "fedora_rescue:none:$rescue:fedora_volumes"
    reject_fedora fedora_writable
fi

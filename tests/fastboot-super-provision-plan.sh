#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Original liblp phase/restart fixtures; sparse files, no devices or compilation.
set -Eeuo pipefail
export LC_ALL=C
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=../src/image/fastboot-singleboot-layout.sh
# shellcheck disable=SC1091
source "$root/src/image/fastboot-singleboot-layout.sh"
planner=$root/src/image/plan-super-provision.sh
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
fastboot_super_layout 4294967296 seed > "$work/seed.json"
make_phase() {
    local capacity=$1 phase=$2 output=$3 format=${4:-legacy} plan group usable
    local -a partitions
    plan=$(fastboot_super_layout "$capacity" "$phase" "$format")
    group=$(jq -er .group.name <<< "$plan")
    usable=$(jq -er .usable_payload_bytes <<< "$plan")
    mapfile -t partitions < <(fastboot_super_partition_args <<< "$plan")
    lpmake --device-size "$capacity" --super-name super --alignment 1048576 \
        --metadata-size 65536 --metadata-slots 3 --group "$group:$usable" \
        "${partitions[@]}" \
        --output "$work/metadata.img" > /dev/null 2> "$work/tool.log"
    truncate -s 8589934592 "$output"
    lpflash "$output" "$work/metadata.img" > /dev/null 2> "$work/tool.log"
    (( $(stat -c %b "$output") * 512 <= 1048576 ))
}
copy_slot() {
    local input=$1 output=$2 slot=$3 block
    for block in "$((3 + slot * 16))" "$((51 + slot * 16))"; do
        dd if="$input" of="$output" bs=4096 skip="$block" seek="$block" count=16 conv=notrunc status=none
    done
}
check() {
    TMPDIR="$work" bash "$planner" "$work/seed.json" "$1" > "$work/result.json"
    jq -e --arg action "$2" --argjson initialize "$3" '.action==$action and
      .may_initialize_swap==$initialize and (.rescue_payload_relocation_required|not) and
      .seed_layout.partitions[1].start_byte==.target_layout.partitions[1].start_byte and
      .target_layout.super_bytes==8589934592 and (.device_write_executed|not)' "$work/result.json" >/dev/null
}
reject() {
    if TMPDIR="$work" bash "$planner" "$work/seed.json" "$1" > "$work/refused.json" 2> "$work/refused.log"; then exit 1; fi
    [[ ! -s $work/refused.json ]]
}
make_phase 4294967296 seed "$work/initial.raw"
make_phase 8589934592 growing "$work/growing.raw"
make_phase 8589934592 ready "$work/ready.raw"
check "$work/initial.raw" grow-fresh-seed true
cp --sparse=always "$work/initial.raw" "$work/mixed.raw"
copy_slot "$work/growing.raw" "$work/mixed.raw" 2
check "$work/mixed.raw" grow-fresh-seed true
check "$work/growing.raw" grow-fresh-seed true
cp --sparse=always "$work/growing.raw" "$work/mixed.raw"
copy_slot "$work/ready.raw" "$work/mixed.raw" 0
check "$work/mixed.raw" finish-ready-metadata false
check "$work/ready.raw" verify-ready false
cp --sparse=always "$work/initial.raw" "$work/conflict.raw"
copy_slot "$work/ready.raw" "$work/conflict.raw" 2
reject "$work/conflict.raw"
grep -q 'phases conflict' "$work/refused.log"
cp --sparse=always "$work/ready.raw" "$work/damaged.raw"
for offset in 143360 339968; do printf '\000' | dd of="$work/damaged.raw" bs=1 seek="$offset" conv=notrunc status=none; done
check "$work/damaged.raw" finish-ready-metadata false
truncate -s 8589934592 "$work/empty.raw"
reject "$work/empty.raw"
# A valid foreign slot is not a torn transaction and must never be repaired.
lpmake --device-size 8589934592 --super-name super --alignment 1048576 \
    --metadata-size 65536 --metadata-slots 3 --group android:8588886016 \
    --partition system_b:none:1718616064:android --partition system_a:none:6870269952:android \
    --output "$work/metadata.img" >/dev/null 2> "$work/tool.log"
truncate -s 8589934592 "$work/foreign.raw"
lpflash "$work/foreign.raw" "$work/metadata.img" >/dev/null 2> "$work/tool.log"
copy_slot "$work/foreign.raw" "$work/damaged.raw" 2
reject "$work/damaged.raw"
grep -q 'foreign valid layout' "$work/refused.log"
esp_seed=$(fastboot_esp_seed_bytes)
fastboot_seed_layout 536870912 "$esp_seed" esp > "$work/esp-seed.json"
if fastboot_seed_layout 536870913 "$esp_seed" esp >/dev/null; then exit 1; fi
if fastboot_super_layout 4294967296 seed esp >/dev/null; then exit 1; fi
make_phase "$esp_seed" seed "$work/esp-initial.raw" esp
make_phase 8589934592 growing "$work/esp-growing.raw" esp
make_phase 8589934592 ready "$work/esp-ready.raw" esp
check_esp() {
    TMPDIR="$work" bash "$planner" "$work/seed.json" "$1" "$work/esp-seed.json" > "$work/esp-result.json"
    jq -e --arg action "$2" --argjson legacy "$(fastboot_super_layout 8589934592)" '
      .action==$action and .target_layout.schema_version==4 and
      .target_layout.partitions[0]==$legacy.partitions[0] and
      .seed_layout.partitions[1].start_byte==.target_layout.partitions[1].start_byte and
      .target_layout.partitions[1].bytes+805306368==$legacy.partitions[1].bytes and
      .seed_layout.partitions[2]==.target_layout.partitions[2] and
      .target_layout.partitions[2].bytes==805306368 and (.device_write_executed|not)' "$work/esp-result.json" >/dev/null
}
check_esp "$work/esp-initial.raw" grow-fresh-seed
copy_slot "$work/esp-growing.raw" "$work/esp-initial.raw" 2
check_esp "$work/esp-initial.raw" grow-fresh-seed
copy_slot "$work/esp-ready.raw" "$work/esp-growing.raw" 0
check_esp "$work/esp-growing.raw" finish-ready-metadata
check_esp "$work/esp-ready.raw" verify-ready
reject "$work/esp-ready.raw"
copy_slot "$work/ready.raw" "$work/esp-ready.raw" 2
if check_esp "$work/esp-ready.raw" verify-ready 2> "$work/refused.log"; then exit 1; fi
grep -q 'conflicting layout formats' "$work/refused.log"
printf 'Original-tool seed growth, mixed-phase restart, ready-only metadata completion, corrupt-copy and previous/foreign-installation refusals passed.\n'

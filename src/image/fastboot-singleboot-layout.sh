#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Pure calculations for a capacity-derived Android logical-partition container.
# Sourcing this file neither probes nor writes a device.

fastboot_rescue_kernel() {
    jq -e '
        .kernel_rpm_signature=="verified COPR signature" and
        (.kernel_source_commit|test("^[a-f0-9]{40}$")) and
        ((.kernel_profile=="normal" and
          .kernel_family=="senemos-uke-linux-kernel-mainline" and
          .kernel_repository=="mcc45tr/uke-linux" and
          ((.kernel_release|test("^7[.]4[.][0-9]+-senemos$")) or
           ((.rpm_version_release|test("^7[.](3[.][0-9]+|4[.]0)-[1-9][0-9]*$")) and .kernel_release==(.rpm_version_release+"-senemos")) or
           ((.kernel_release|test("^7[.]3[.](5-([2-9][0-9]|[1-9][0-9]{2,})|6-[1-9][0-9]*)$")) and
            .kernel_release==.rpm_version_release)))
         or
         (.kernel_profile=="unstable" and
          .kernel_family=="senemos-uke-linux-kernel-mainline-dev" and
          (.kernel_repository=="mcc45tr/uke-linux-dev" or (.kernel_repository=="mcc45tr/uke-linux" and
            .kernel_key_fingerprint=="30DFB81A724CE0762F9DF77F844A293E5068FAFE" and .rpm_version_release=="7.3.9-72")) and .rpm_dist==".fc46" and
          (.rpm_version_release|test("^7[.](3[.][0-9]+|4[.]0)-[1-9][0-9]*$")) and
          (.kernel_release==(.rpm_version_release+"-unstable") or
           (.kernel_repository=="mcc45tr/uke-linux-dev" and .kernel_release==(.rpm_version_release+"-senemos-development")))))
    ' "$1" >/dev/null
}

fastboot_super_layout() {
    local capacity=$1 phase=${2:-ready} format=${3:-legacy}
    local group alignment=1048576 metadata_size=65536 metadata_slots=3
    local metadata_bytes first_byte last_byte usable swap rescue unallocated esp=0 minimum_rescue=805306368
    [[ $capacity =~ ^[1-9][0-9]{0,12}$ ]] || return 2
    case $phase in ready) group=uke_linux;; seed) group=uke_seed;; growing) group=uke_growing;; *) return 2;; esac
    case $format in
        legacy) ;;
        esp)
            ((capacity >= $(fastboot_esp_seed_bytes))) || return 2
            group=uke_esp_${group#uke_}
            esp=805306368
            minimum_rescue=536870912
            ;;
        *) return 2;;
    esac
    # Bound all arithmetic and reject geometries too small for the actual rescue.
    ((capacity <= 2199023255552)) || return 2
    # liblp reserved bytes + two geometry records + primary/backup metadata slots.
    metadata_bytes=$((4096 + 2 * 4096 + 2 * metadata_size * metadata_slots))
    first_byte=$(((metadata_bytes + alignment - 1) / alignment * alignment))
    last_byte=$((capacity / alignment * alignment))
    usable=$((last_byte - first_byte))
    ((usable > 0)) || return 2
    # Preserve the swap allocation and take the fixed ESP from rescue's share.
    swap=$((usable / alignment))
    swap=$((swap * 80 / 100))
    swap=$((swap * alignment))
    rescue=$((usable - swap - esp))
    ((swap >= alignment && rescue >= minimum_rescue)) || return 2
    unallocated=$((capacity - metadata_bytes - swap - rescue - esp))
    jq -n --argjson capacity "$capacity" --argjson first "$first_byte" \
        --argjson usable "$usable" --argjson swap "$swap" --argjson rescue "$rescue" \
        --argjson padding "$unallocated" --argjson metadata "$metadata_bytes" \
        --arg phase "$phase" --arg group "$group" --argjson esp "$esp" \
        --argjson alignment "$alignment" --argjson msize "$metadata_size" --argjson slots "$metadata_slots" \
        '{schema_version:3,super_bytes:$capacity,phase:$phase,partition_table_changes:false,
          layout_kind:"liblp",metadata_size:$msize,metadata_slots:$slots,
          metadata_reserved_bytes:$metadata,alignment_bytes:$alignment,
          first_logical_byte:$first,usable_payload_bytes:$usable,alignment_padding_bytes:$padding,
          group:{name:$group,maximum_size:$usable},allocation_order:["system_b","system_a"],
          rescue_relocation_required:false,
          partitions:[
            {name:"system_a",label:"linux_swap",role:"swap",format:"swap",bytes:$swap,start_byte:($first+$esp+$rescue),percentage:80},
            {name:"system_b",label:"FEDORA_RESCUE",role:"fedora-live-rescue",format:"ext4",bytes:$rescue,start_byte:($first+$esp),percentage:20}],
          opt_partition:false,android_restore:"restore matching stock super and boot cohort; GPT geometry remains unchanged",
          physical_acceptance:false} |
         if $esp == 0 then . else
           .schema_version=4 |
           .allocation_order=["esp","system_b","system_a"] |
           del(.partitions[1].percentage) |
           .partitions += [{name:"esp",label:"FEDORA_ESP",role:"efi-system",format:"fat32",bytes:$esp,start_byte:$first}]
         end'
}

fastboot_super_format() {
    case $1 in 3) printf 'legacy\n';; 4) printf 'esp\n';; *) return 2;; esac
}

fastboot_super_partition_args() {
    jq -er '.group.name as $group | .partitions as $partitions |
        .allocation_order[] as $name |
        $partitions[] | select(.name==$name) | "--partition", "\(.name):none:\(.bytes):\($group)"'
}

fastboot_esp_seed_bytes() {
    # This contract leaves 512 MiB for the complete Fedora rescue payload.
    printf '6710886400\n'
}

fastboot_signed_super_format() {
    jq -er --argjson esp "$(fastboot_esp_seed_bytes)" '
        select(.schema_version==1 and .seed_contract_bytes==4294967296 and .kernel_capability_verified) |
        if has("esp_seed_contract_bytes") then
            select(.esp_seed_contract_bytes==$esp) | "esp"
        else "legacy" end' "$1"
}

fastboot_seed_layout() {
    local rescue_bytes=$1 minimum_super=$2 format=${3:-legacy} aligned capacity layout
    [[ $rescue_bytes =~ ^[1-9][0-9]{0,11}$ && $minimum_super =~ ^[1-9][0-9]{0,12}$ ]] || return 2
    ((rescue_bytes <= 68719476736 && minimum_super <= 2199023255552)) || return 2
    if [[ $format == esp ]]; then
        capacity=$(fastboot_esp_seed_bytes)
    else
        aligned=$(((rescue_bytes + 1048575) / 1048576 * 1048576))
        capacity=$((aligned * 5 + 1048576))
        ((capacity >= 4294967296)) || capacity=4294967296
    fi
    ((capacity <= minimum_super)) || return 2
    layout=$(fastboot_super_layout "$capacity" seed "$format") || return 2
    ((rescue_bytes <= $(jq -er '.partitions[1].bytes' <<< "$layout"))) || return 2
    printf '%s\n' "$layout"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -Eeuo pipefail
    case ${1:-} in
        layout) [[ $# -ge 2 && $# -le 4 ]]; fastboot_super_layout "$2" "${3:-ready}" "${4:-legacy}";;
        seed) [[ $# == 3 || $# == 4 ]]; fastboot_seed_layout "$2" "$3" "${4:-legacy}";;
        *) printf 'Usage: %s layout SUPER_BYTES [ready|seed|growing] [legacy|esp] | seed RESCUE_BYTES MINIMUM_SUPER_BYTES [legacy|esp]\n' "${0##*/}" >&2; exit 2;;
    esac
fi

# Require the archived plan to match the requested slot scope byte for byte.
fastboot_verify_plan() {
    local archive=$1 profile_dir=$2 expected
    case $3 in
        true) expected=fastboot-info-both-slots.txt.in ;;
        false) expected=fastboot-info.txt ;;
        *) return 1 ;;
    esac
    unzip -p "$archive" android-info.txt | cmp - "$profile_dir/android-info.txt" || return 1
    unzip -p "$archive" fastboot-info.txt | cmp - "$profile_dir/$expected"
}

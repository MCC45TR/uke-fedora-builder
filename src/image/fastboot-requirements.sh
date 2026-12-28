#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Generate android-info checks for one measured Uke partition layout.
fastboot_partition_requirements() {
    (( $# == 2 )) || return 1
    local names=$1 geometry=$2 rows partition bytes options
    [[ -f $geometry && ! -L $geometry ]] || return 1
    # Validate the complete document before emitting any requirements. Keep
    # the caller's destination order and the original Fastboot hex spellings.
    rows=$(jq -ers --argjson names "$names" '
        select(length == 1) | .[0] |
        select(($names | type == "array" and length > 0 and
            all(.[]; type == "string" and test("^[a-z0-9_]+$")) and
            (unique | length) == length) and
            .product == "uke" and (.partitions | type == "object") and
            (.partitions | keys) == ($names | sort) and
            all(.partitions[]; type == "number" and floor == . and . > 0 and . <= 2199023255552)) |
        $names[] as $name | [$name, (.partitions[$name] | floor)] | @tsv
    ' -- "$geometry") || return 1
    printf 'require product=uke\nrequire is-userspace=no\nrequire slot-count=2\n'
    while IFS=$'\t' read -r partition bytes; do
        options=$(printf '0x%x\n0x%08x\n0x%016x\n0x%X\n0x%08X\n0x%016X\n' \
            "$bytes" "$bytes" "$bytes" "$bytes" "$bytes" "$bytes" | LC_ALL=C sort -u | paste -sd '|') || return 1
        printf 'require partition-size:%s=%s\n' "$partition" "$options"
    done <<< "$rows"
}

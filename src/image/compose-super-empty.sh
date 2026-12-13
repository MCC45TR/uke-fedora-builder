#!/usr/bin/env bash
# Compose the AOSP metadata-only ZIP entry from the published super seed layout.
set -Eeuo pipefail
export LC_ALL=C
[[ $# == 2 && -f $1 && ! -e $2 && ! -L $2 ]]
layout=$1 output=$2
repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
# shellcheck source=fastboot-singleboot-layout.sh
# shellcheck disable=SC1091
source "$repo/src/image/fastboot-singleboot-layout.sh"
capacity=$(jq -er .super_bytes "$layout")
format=$(fastboot_super_format "$(jq -er .schema_version "$layout")")
[[ $(jq -Sc . "$layout") == "$(fastboot_super_layout "$capacity" seed "$format" | jq -Sc .)" ]]
read -r metadata slots alignment group usable < <(
    jq -er '[.metadata_size,.metadata_slots,.alignment_bytes,.group.name,.group.maximum_size]|@tsv' "$layout"
)
mapfile -t partitions < <(fastboot_super_partition_args < "$layout")
lpmake --device-size "$capacity" --super-name super --alignment "$alignment" \
    --metadata-size "$metadata" --metadata-slots "$slots" --group "$group:$usable" \
    "${partitions[@]}" \
    --output "$output"
bytes=$(stat -c %s "$output")
(( bytes > 4096 && bytes <= 4096 + metadata ))

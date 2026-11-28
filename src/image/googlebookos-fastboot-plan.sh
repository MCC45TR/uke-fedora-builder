#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

replace_fedora=false
if [[ ${1:-} == --replace-fedora ]]; then
    replace_fedora=true
    shift
fi
[[ $# == 2 && -f $1 && ! -L $1 && ! -e $2 && ! -L $2 ]] || {
    printf 'Usage: %s [--replace-fedora] GEOMETRY_JSON NEW_PLAN_DIR\n' "${0##*/}" >&2
    exit 2
}
geometry=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$root/fastboot-requirements.sh"

# The GooglebookOS boot cohort has an independent init_boot image.
# Generate physical destinations explicitly so the current slot is immaterial.
slots=(vendor_boot init_boot dtbo boot vbmeta)
destinations=(super)
for part in "${slots[@]}"; do
    destinations+=("${part}_a" "${part}_b")
done
if [[ $replace_fedora == true ]]; then
    destinations+=(metadata userdata)
fi
partition_names=$(printf '%s\n' "${destinations[@]}" | jq -R . | jq -s .)
work=$(mktemp -d -- "${output%/*}/.gbos-fastboot-plan.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/output"
{
    fastboot_partition_requirements "$partition_names" "$geometry"
    printf 'require snapshot-update-status=none\n'
} > "$work/output/android-info.txt"
{
    printf 'version 1\n'
    for partition in "${destinations[@]}"; do
        printf 'flash %s %s.img\n' "$partition" "${partition%_[ab]}"
    done
} > "$work/output/fastboot-info.txt"
jq -n --slurpfile geometry "$geometry" --argjson destinations "$partition_names" \
    --argjson replace_fedora "$replace_fedora" '
    {schema_version:1,product:"uke",shared_super_replacement:true,archive_created:false,
     measured_geometry:$geometry[0],ordered_flash_destinations:$destinations} +
    if $replace_fedora then {install_mode:"replace_fedora",userdata_policy:"fresh_encrypted_format",
        metadata_policy:"fresh_ext4"} else {} end' > "$work/output/fastboot-plan.json"
mv -nT -- "$work/output" "$output"
[[ ! -d $work/output ]]

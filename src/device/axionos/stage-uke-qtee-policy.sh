#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the native Qualcomm TEE policy for the pinned AxionOS mount tree.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 2 ]] || {
    printf 'Usage: %s AXION_MOUNT_TREE NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
stock=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
[[ -d $stock && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/qtee-policy-lock.json
work=$(mktemp -d -- "${output%/*}/.axion-uke-policy.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT

version=$(jq -er '.policy_version' "$lock")
mapping=$(jq -er '.mapping_version' "$lock")
[[ $(jq -er '.ota_sha256' "$lock") == "$(jq -er '.ota_sha256' "$profile/qtee-lock.json")" ]]
jq -er '.stock_files | to_entries[] | [.key,.value] | @tsv' "$lock" > "$work/inputs"
while IFS=$'\t' read -r path digest; do
    [[ -f $stock/$path && $(realpath -e -- "$stock/$path") == "$stock/$path" ]]
    if ! printf '%s  %s\n' "$digest" "$stock/$path" | sha256sum --check --strict --status; then
        printf 'AxionOS policy input mismatch for %s\n' "$path" >&2
        exit 1
    fi
done < "$work/inputs"

platform=system/etc/selinux
vendor=vendor/etc
odm=odm/etc/selinux
for file in plat_sepolicy_vers.txt genfs_labels_version.txt; do
    [[ $(<"$stock/$vendor/selinux/$file") == "$mapping" ]]
done
binary_version=$(od -An -tu4 -j16 -N4 "$stock/$odm/precompiled_sepolicy")
[[ ${binary_version// /} == "$version" ]]
cmp "$stock/$platform/plat_sepolicy_and_mapping.sha256" \
    "$stock/$odm/precompiled_sepolicy.plat_sepolicy_and_mapping.sha256"
for partition in system_ext product; do
    name=${partition}_sepolicy_and_mapping.sha256
    cmp "$stock/$partition/etc/selinux/$name" "$stock/$odm/precompiled_sepolicy.$name"
done

result=$work/result
mkdir -p "$result/$vendor/selinux" "$result/$odm"
{
    cat "$stock/$vendor/selinux/vendor_sepolicy.cil"
    printf '\n'
    cat "$here/../googlebookos/keymint/mica-202604/qtee.cil" "$profile/qtee-gatekeeper.cil"
} > "$result/$vendor/selinux/vendor_sepolicy.cil"
{
    cat "$stock/$vendor/selinux/vendor_file_contexts"
    # The pinned policy already grants the QTI services access to tee_device.
    printf '\n/dev/tee[0-9]+    u:object_r:tee_device:s0\n'
} > "$result/$vendor/selinux/vendor_file_contexts"
{
    cat "$stock/$vendor/ueventd.rc"
    printf '\n# The Linux TEE normal-client slots are 0 through 15.\n'
    for ((index = 0; index < 16; index++)); do
        printf '/dev/tee%d 0660 root system\n' "$index"
    done
} > "$result/$vendor/ueventd.rc"

# Android init selects the matching precompiled ODM policy on this release.
# Keep the stock platform checksums and compile the amended policy with neverallow checks.
secilc -m -M true -G -c "$version" -o "$result/$odm/precompiled_sepolicy" -f /dev/null \
    "$stock/$platform/plat_sepolicy.cil" "$stock/$platform/mapping/$mapping.cil" \
    "$stock/system_ext/etc/selinux/system_ext_sepolicy.cil" \
    "$stock/system_ext/etc/selinux/mapping/$mapping.cil" \
    "$stock/product/etc/selinux/product_sepolicy.cil" \
    "$stock/product/etc/selinux/mapping/$mapping.cil" \
    "$stock/$vendor/selinux/plat_pub_versioned.cil" "$result/$vendor/selinux/vendor_sepolicy.cil" \
    "$stock/$odm/odm_sepolicy.cil" "$stock/$platform/plat_sepolicy_genfs_$mapping.cil"
chmod 0644 "$result/$vendor/ueventd.rc" "$result/$vendor/selinux/"* "$result/$odm/precompiled_sepolicy"
(
    cd "$result"
    sha256sum "$odm/precompiled_sepolicy" "$vendor/selinux/"* "$vendor/ueventd.rc" > SHA256SUMS
)
mv -T --no-clobber "$result" "$output"
[[ ! -e $result ]]

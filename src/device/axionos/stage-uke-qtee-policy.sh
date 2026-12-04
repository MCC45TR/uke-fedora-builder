#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the native device policy for the pinned AxionOS mount tree.
set -Eeuo pipefail
export LC_ALL=C
umask 077
native_wireless=false
if (( $# >= 6 )) && [[ ${!#} == --native-wireless ]]; then
    native_wireless=true
    set -- "${@:1:$(( $# - 1 ))}"
fi
turnip=false
if (( $# == 8 )) && [[ $8 == --activate-turnip ]]; then
    turnip=true
    set -- "${@:1:7}"
fi
native_graphics=false
if (( $# == 7 )) && [[ $7 == --native-graphics-userspace ]]; then
    native_graphics=true
    set -- "${@:1:6}"
fi
native_render_node=false
if (( $# == 6 )) && [[ $5 == --firmware-readback && $6 == --native-render-node ]]; then
    native_render_node=true
    set -- "${@:1:5}"
fi
firmware_readback=false
if (( $# == 5 )) && [[ $5 == --firmware-readback ]]; then
    firmware_readback=true
    set -- "${@:1:4}"
fi
if (( $# != 2 )) && { (( $# != 4 )) || [[ $3 != --native-firmware ]]; }; then
    printf 'Usage: %s AXION_MOUNT_TREE NEW_OUTPUT [--native-firmware ADMITTED_ZAP [--firmware-readback [--native-render-node [--native-graphics-userspace [--activate-turnip]]]]] [--native-wireless]\n' "${0##*/}" >&2
    exit 64
fi
[[ $native_graphics == false || $native_render_node == true ]]
[[ $turnip == false || $native_graphics == true ]]
[[ $native_wireless == false || $firmware_readback == true ]]
native_zap=
if (( $# == 4 )); then
    [[ -f $4 && ! -L $4 ]] || {
        printf 'The admitted ZAP must be a regular file\n' >&2
        exit 1
    }
    native_zap=$(realpath -e -- "$4")
fi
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
ota=$(jq -er '.ota_sha256' "$lock")
[[ $ota == "$(jq -er '.ota_sha256' "$profile/qtee-lock.json")" ]]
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
firmware_files=()
if [[ -n $native_zap ]]; then
    firmware_lock=$profile/native-firmware-lock.json
    jq -er --arg ota "$ota" '
        select(.schema_version == 1 and .ota_sha256 == $ota and (.files | length == 5)) |
        .files[] | [.source, .target, .bytes, .sha256] | @tsv
    ' "$firmware_lock" > "$work/firmware-inputs"
    while IFS=$'\t' read -r source target bytes digest; do
        [[ $target =~ ^qcom/(gen71100_(gmu\.bin|sqe\.fw|zap\.mbn)|uke/touch/(csot|tm)/normal\.bin)$ &&
            $bytes =~ ^[1-9][0-9]*$ && $digest =~ ^[a-f0-9]{64}$ ]]
        if [[ $target == qcom/gen71100_zap.mbn ]]; then
            [[ $source == admitted-zap ]]
            input=$native_zap
        else
            [[ $source =~ ^(vendor|odm)/firmware/[a-z0-9_]+\.[a-z0-9]+$ ]]
            input=$stock/$source
            [[ -f $input && $(realpath -e -- "$input") == "$input" ]]
        fi
        destination=vendor/firmware/uke-native/$target
        [[ ! -e $result/$destination ]]
        mkdir -p -- "$result/${destination%/*}"
        install -m 0644 -- "$input" "$result/$destination"
        if [[ $(stat -c %s -- "$result/$destination") != "$bytes" ]] ||
            ! printf '%s  %s\n' "$digest" "$result/$destination" | sha256sum --check --strict --status; then
            printf 'AxionOS native firmware input mismatch for %s\n' "$target" >&2
            exit 1
        fi
        firmware_files+=("$destination")
    done < "$work/firmware-inputs"
    [[ ${#firmware_files[@]} == 5 ]]
fi
{
    cat "$stock/$vendor/selinux/vendor_sepolicy.cil"
    printf '\n'
    cat "$here/../googlebookos/keymint/mica-202604/qtee.cil" "$profile/qtee-gatekeeper.cil" \
        "$profile/native-health-telemetry.cil"
    if [[ -n $native_zap ]]; then
        printf '\n'
        cat "$profile/native-firmware.cil"
        if "$firmware_readback"; then
            cat "$profile/firmware-path-reader.cil"
        fi
        if "$native_wireless"; then
            cat "$profile/native-wireless-loader.cil"
        fi
    fi
} > "$result/$vendor/selinux/vendor_sepolicy.cil"
{
    contexts=$stock/$vendor/selinux/vendor_file_contexts
    if "$native_render_node"; then
        awk '
            $1 == "/dev/dri/renderD128" {
                if (++matches != 1 || NF != 2 || $2 != "u:object_r:graphics_device:s0") exit 1
                count = split("-- -b -c -d -l -p -s", modes, " ")
                for (i = 1; i <= count; ++i) {
                    type = modes[i] == "-c" ? "gpu_device" : "graphics_device"
                    print $1, modes[i], "u:object_r:" type ":s0"
                }
                next
            }
            { print }
            END { if (matches != 1) exit 1 }
        ' "$contexts"
    else
        cat "$contexts"
    fi
    # The pinned policy already grants the QTI services access to tee_device.
    printf '\n/dev/tee[0-9]+    u:object_r:tee_device:s0\n'
    for file in "${firmware_files[@]}"; do
        printf '^/%s$ -- u:object_r:vendor_uke_native_firmware_file:s0\n' "${file//./[.]}"
    done
    if "$native_graphics"; then
        cat "$profile/native-graphics.file_contexts"
    fi
    if "$turnip"; then
        cat "$profile/turnip.file_contexts"
    fi
    if "$native_wireless"; then
        cat "$profile/native-wireless.file_contexts"
    fi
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
if "$turnip"; then
    cat "$profile/turnip-mountpoint.cil" >> "$result/$vendor/selinux/vendor_sepolicy.cil"
fi
secilc -m -M true -G -c "$version" -o "$result/$odm/precompiled_sepolicy" -f /dev/null \
    "$stock/$platform/plat_sepolicy.cil" "$stock/$platform/mapping/$mapping.cil" \
    "$stock/system_ext/etc/selinux/system_ext_sepolicy.cil" \
    "$stock/system_ext/etc/selinux/mapping/$mapping.cil" \
    "$stock/product/etc/selinux/product_sepolicy.cil" \
    "$stock/product/etc/selinux/mapping/$mapping.cil" \
    "$stock/$vendor/selinux/plat_pub_versioned.cil" "$result/$vendor/selinux/vendor_sepolicy.cil" \
    "$stock/$odm/odm_sepolicy.cil" "$stock/$platform/plat_sepolicy_genfs_$mapping.cil"
chmod 0644 "$result/$vendor/ueventd.rc" "$result/$vendor/selinux/"* "$result/$odm/precompiled_sepolicy"
wireless_targets=()
if "$native_wireless"; then
    path=vendor/firmware/uke-native
    mkdir -- "$result/$path/ath11k" "$result/$path/qca6750"
    wireless_targets=("$path/regulatory.db" "$path/regulatory.db.p7s")
    for target in "${wireless_targets[@]}"; do
        install -m 0644 -- /dev/null "$result/$target"
    done
fi
(
    cd "$result"
    sha256sum "$odm/precompiled_sepolicy" "$vendor/selinux/"* "$vendor/ueventd.rc" \
        "${firmware_files[@]}" "${wireless_targets[@]}" > SHA256SUMS
)
mv -T --no-clobber "$result" "$output"
[[ ! -e $result ]]

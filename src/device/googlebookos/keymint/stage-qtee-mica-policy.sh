#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

external=false
native_gatekeeper=false
if [[ ${1:-} == --external-boot ]]; then
    external=true
    shift
fi
if [[ ${1:-} == --native-gatekeeper ]]; then
    native_gatekeeper=true
    shift
fi
if [[ $# != 3 || ! -d $1 || ! -d $2 || -e $3 || -L $3 ]]; then
    printf 'Usage: %s [--external-boot] [--native-gatekeeper] VERIFIED_MICA_SPLIT_CIL VERIFIED_VENDOR_ETC NEW_OUTPUT_DIR\n' "${0##*/}" >&2
    exit 64
fi
cil=$(realpath -e -- "$1")
etc=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
policy_dir=$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")/mica-202604
contexts=$etc/selinux/vendor_file_contexts
policy=$etc/selinux/vendor_sepolicy.cil
ueventd=$etc/ueventd.rc

[[ $(<"$etc/selinux/plat_sepolicy_vers.txt") == 202604 ]]
[[ $(<"$etc/selinux/genfs_labels_version.txt") == 202604 ]]
policy_version=$(od -An -tu4 -j16 -N4 "$etc/selinux/precompiled_sepolicy")
[[ ${policy_version// /} == 30 ]]
cmp -- "$cil/vendor.cil" "$policy"
cmp -- "$cil/vendor-pub.cil" "$etc/selinux/plat_pub_versioned.cil"
for name in plat.cil plat-mapping.cil plat-genfs.cil system_ext.cil system_ext-mapping.cil \
    product.cil product-mapping.cil; do
    [[ -s $cil/$name ]]
done
if grep -Eq '^/dev/tee[0-9\[]|vendor_sysfs_uke_tee' "$contexts" "$ueventd" "$policy"; then
    printf 'The Mica input already contains a native TEE path or policy type\n' >&2
    exit 1
fi

work=$(mktemp -d -- "${output%/*}/uke-qtee-policy.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -p "$work/result/selinux"
result=$work/result
{
    cat -- "$policy"
    printf '\n'
    cat -- "$policy_dir/qtee.cil"
    if [[ $native_gatekeeper == true ]]; then
        cat -- "$policy_dir/qtee-gatekeeper.cil"
    fi
} > "$result/selinux/vendor_sepolicy.cil"
{
    cat -- "$contexts"
    printf '\n/dev/tee[0-9]+    u:object_r:tee_device:s0\n'
    printf '%s\n' '/dev/block/platform/soc/1d84000\.ufshc/by-name/ssd    u:object_r:vendor_ssd_block_device:s0'
    if [[ $external == true ]]; then
        printf '%s\n' '/dev/block/by-name/ssd    u:object_r:vendor_ssd_block_device:s0'
    fi
} > "$result/selinux/vendor_file_contexts"
{
    cat -- "$ueventd"
    printf '\n# Linux TEE reserves half of its 32 slots for normal clients.\n'
    for ((index = 0; index < 16; index++)); do
        printf '/dev/tee%d 0660 root system\n' "$index"
    done
} > "$result/ueventd.rc"

if [[ $external == true ]]; then
    mkdir -p "$result/init/hw"
    awk '
        $0 == "    wait /dev/block/platform/soc/${ro.boot.bootdevice}" {
            print "    wait /dev/block/by-name"
            ++waits
            next
        }
        $0 == "    symlink /dev/block/platform/soc/${ro.boot.bootdevice} /dev/block/bootdevice" {
            print "    symlink /dev/block /dev/block/bootdevice"
            ++links
            next
        }
        {print}
        END {exit waits != 1 || links != 1}
    ' "$etc/init/hw/init.target.rc" > "$result/init/hw/init.target.rc" || {
        printf 'The Mica init file must contain one stock boot-device alias action\n' >&2
        exit 1
    }
    chmod 0644 "$result/init/hw/init.target.rc"
fi

input=()
for name in plat.cil plat-mapping.cil plat-compat.cil system_ext.cil system_ext-mapping.cil \
    system_ext-compat.cil product.cil product-mapping.cil vendor-pub.cil; do
    if [[ -f $cil/$name ]]; then
        input+=("$cil/$name")
    fi
done
input+=("$result/selinux/vendor_sepolicy.cil")
if [[ -f $cil/odm.cil ]]; then input+=("$cil/odm.cil"); fi
input+=("$cil/plat-genfs.cil")
secilc -m -M true -G -c 30 -o "$result/selinux/precompiled_sepolicy" -f /dev/null "${input[@]}"
chmod 0644 "$result/ueventd.rc" "$result/selinux/"*
mv -nT -- "$result" "$output"
[[ ! -e $result ]]

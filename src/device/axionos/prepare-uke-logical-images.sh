#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare the pinned AxionOS vendor and ODM images for shared boot AVB.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077
wireless_activation=()
wireless_bundle=()
wireless_policy=()
if (( $# )) && [[ ${!#} == --activate-native-wireless ]]; then
    wireless_activation=(--activate-native-wireless)
    wireless_bundle=(--wireless)
    wireless_policy=(--native-wireless)
    set -- "${@:1:$(( $# - 1 ))}"
fi
turnip_inputs=()
turnip_activation=()
if (( $# >= 3 )) && [[ ${@: -3:1} == --activate-turnip ]]; then
    turnip_inputs=("$(realpath -e -- "${@: -2:1}")" "$(realpath -e -- "${!#}")")
    turnip_activation=(--activate-turnip)
    set -- "${@:1:$(( $# - 3 ))}"
fi
graphics_export=()
if (( $# >= 3 )) && [[ ${@: -3:1} == --graphics-userspace-export ]]; then
    graphics_export=("$(realpath -e -- "${@: -2:1}")" "${!#}")
    set -- "${@:1:$(( $# - 3 ))}"
fi
activation=()
if (( $# )) && [[ ${!#} == --activate-native-graphics ]]; then
    activation=(--activate-native-graphics)
    set -- "${@:1:$(( $# - 1 ))}"
fi
native=()
if (( $# >= 4 )) && [[ ${@: -4:1} == --native-graphics ]]; then
    native=("${@: -3}")
    set -- "${@:1:$(( $# - 4 ))}"
fi
[[ $# == 6 || $# == 7 || $# == 9 || $# == 10 ]] || {
    printf 'Usage: %s STOCK_IMAGES PLATFORM_POLICY_TREE QTEE_RPM COPR_TRUST_DB VERITYSETUP NEW_OUTPUT [SHARED_BOOT_CORE_RPM [STOCK_SYSTEM_IMAGE INIT_BUILD_DIRECTORY_OR_RPM [INIT_RPM_SHA256]]] [--native-graphics ADMITTED_ZAP LATE_BUNDLE BUNDLE_SHA256 [--activate-native-graphics [--graphics-userspace-export EXPORT INVENTORY_SHA256 [--activate-turnip TURNIP_RPM TURNIP_TRUST_DB]]]] [--activate-native-wireless]\n' "${0##*/}" >&2
    exit 64
}
if (( ${#activation[@]} && ! ${#native[@]} )); then
    printf 'Native graphics activation requires the native graphics cohort.\n' >&2
    exit 64
fi
if (( ${#wireless_activation[@]} )) && (( ! ${#activation[@]} || $# < 9 )); then
    printf 'Native wireless activation requires the activated graphics cohort and paired AxionOS system and init inputs.\n' >&2
    exit 64
fi
if (( ${#graphics_export[@]} && ! ${#activation[@]} )); then
    printf 'The native graphics userspace requires the activated module and firmware cohort.\n' >&2
    exit 64
fi
if (( ${#turnip_inputs[@]} && ! ${#graphics_export[@]} )); then
    printf 'Turnip activation requires the native graphics userspace export.\n' >&2
    exit 64
fi
if (( ${#turnip_inputs[@]} && $# < 9 )); then
    printf 'Turnip activation with system ANGLE requires the paired AxionOS system image and init input.\n' >&2
    exit 64
fi
stock=$(realpath -e -- "$1")
platform=$(realpath -e -- "$2")
rpm=$(realpath -e -- "$3")
trust=$(realpath -e -- "$4")
verity=$(realpath -e -- "$5")
output=$(realpath -m -- "$6")
core=
if [[ $# -ge 7 ]]; then core=$(realpath -e -- "$7"); fi
firmware=()
if (( ${#native[@]} )); then
    [[ -n $core ]] || {
        printf 'The native graphics cohort requires the matching signed core RPM\n' >&2
        exit 1
    }
    [[ -f ${native[0]} && ! -L ${native[0]} ]]
    firmware=(--native-firmware "$(realpath -e -- "${native[0]}")")
    late_bundle=$(realpath -e -- "${native[1]}")
    late_bundle_sha=${native[2]}
fi
parts=(vendor odm)
init_rpm_digest=()
if [[ $# -ge 9 ]]; then
    stock_system=$(realpath -e -- "$8")
    init_build=$(realpath -e -- "$9")
    if [[ -d $init_build ]]; then
        [[ $# == 9 ]]
    else
        [[ -f $9 && ! -L $9 ]]
        if [[ $# == 10 ]]; then init_rpm_digest=("${10}"); fi
    fi
    parts+=(system)
fi
[[ -d $stock && -d $platform && -f $rpm && -d $trust && -x $verity && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/logical-images.json
ota=$(jq -er '.ota_sha256' "$lock")
epoch=$(jq -er '.filesystem_epoch' "$lock")
[[ $epoch =~ ^[0-9]{1,10}$ && $ota == "$(jq -er '.ota_sha256' "$profile/qtee-lock.json")" &&
   $ota == "$(jq -er '.ota_sha256' "$profile/qtee-policy-lock.json")" ]]

work=$(mktemp -d -- "${output%/*}/.axion-logical.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd "$work"
mkdir result mount-tree
init_rpm=null
if [[ -v init_build && -f $init_build ]]; then
    bash "$here/admit-uke-init-rpm.sh" "$init_build" "$trust" init-rpm "${init_rpm_digest[@]}"
    init_build=$work/init-rpm
    init_rpm=$(jq -ec . init-rpm/rpm-provenance.json)
fi
for part in vendor odm; do
    file=$stock/$part.img
    [[ -f $file && ! -L $file ]]
    cp --reflink=auto --sparse=always -- "$file" "result/$part.img"
    chmod 0600 "result/$part.img"
    hash=$(jq -er --arg name "$part.img" '.stock_images[$name]' "$lock")
    printf '%s  result/%s.img\n' "$hash" "$part" | sha256sum --check --strict --status || {
        printf 'AxionOS stock image digest mismatch for %s\n' "$part" >&2
        exit 1
    }
done
read_device_configuration() {
    local destination=$1 partition directory path
    local -a manifests
    for partition in vendor odm; do
        mkdir -p "$destination/$partition/etc"
        for directory in init vintf; do
            debugfs -R "rdump /etc/$directory $destination/$partition/etc" "result/$partition.img" 2>> extract.log
            [[ -d $destination/$partition/etc/$directory ]]
        done
        mapfile -t manifests < <(debugfs -R 'ls -p /etc' "result/$partition.img" 2>> extract.log |
            awk -F/ '$6 ~ /^manifest[_a-zA-Z0-9-]*\.xml$/ {print "etc/" $6}')
        if debugfs -R 'stat /manifest.xml' "result/$partition.img" 2>> extract.log | grep -q '^Inode:'; then
            manifests+=(manifest.xml)
        fi
        for path in "${manifests[@]}"; do
            debugfs -R "dump /$path $destination/$partition/$path" "result/$partition.img" 2>> extract.log
            [[ -s $destination/$partition/$path ]]
        done
    done
}
graphics_userspace=null
if (( ${#graphics_export[@]} || ${#wireless_activation[@]} )); then
    read_device_configuration stock-config
fi
if (( ${#wireless_activation[@]} )); then
    bash "$here/verify-uke-wireless-config.sh" stock stock-config
fi
if (( ${#graphics_export[@]} )); then
    bash "$here/stage-uke-native-graphics-config.sh" stock-config "${graphics_export[@]}" graphics-userspace "${turnip_activation[@]}"
    read -r stage_digest _ < <(sha256sum graphics-userspace/SHA256SUMS)
    graphics_userspace=$(jq -nc --arg inventory_sha256 "${graphics_export[1]}" --arg stage_sha256 "$stage_digest" \
        '{$inventory_sha256,$stage_sha256}')
fi
cp -- "$platform/system/etc/selinux/plat_file_contexts" platform-file-contexts
hash=$(jq -er '.platform_file_contexts_sha256' "$lock")
printf '%s  platform-file-contexts\n' "$hash" | sha256sum --check --strict --status

{
    printf '%s\n' vendor/build.prop vendor/etc/fstab.qcom
    jq -er '.vendor_files | keys[] | "vendor/" + .' "$profile/qtee-lock.json"
    jq -er '.listener_files | keys[] | "vendor/lib64/" + .' "$profile/qtee-lock.json"
    jq -er '.stock_files | keys[]' "$profile/qtee-policy-lock.json"
    if [[ -n $core ]]; then
        jq -er '.stock_module_gate_files | keys[] | "vendor/" + .' "$lock"
    fi
    if (( ${#turnip_activation[@]} )); then
        printf '%s\n' vendor/etc/init/init.qti.graphics.rc
    fi
    if (( ${#native[@]} )); then
        jq -er '.files[] | .source | select(. != "admitted-zap")' "$profile/native-firmware-lock.json"
    fi
} | sort -u > inputs
while IFS= read -r path; do
    mkdir -p "mount-tree/${path%/*}"
    part=${path%%/*}
    case "$part" in
        vendor|odm)
            debugfs -R "dump /${path#*/} mount-tree/$path" "result/$part.img" 2>> extract.log
            ;;
        system|system_ext|product)
            [[ -f $platform/$path && $(realpath -e -- "$platform/$path") == "$platform/$path" ]]
            cp -- "$platform/$path" "mount-tree/$path"
            ;;
        *) exit 1 ;;
    esac
    [[ -s mount-tree/$path ]]
done < inputs
boot_modules=null
if [[ -n $core ]]; then
    if (( ${#native[@]} )); then
        # Use the same private input for signature admission and module extraction.
        cp --reflink=auto -- "$core" core.rpm
        core=$work/core.rpm
    fi
    bash "$here/stage-uke-boot-modules.sh" mount-tree/vendor "$core" "$trust" boot-modules \
        "${activation[@]}" "${turnip_activation[@]}" "${wireless_activation[@]}"
    boot_modules=$(jq -ec . boot-modules/boot-modules.json)
fi
if (( ${#activation[@]} )); then
    firmware+=(--firmware-readback --native-render-node)
fi
if (( ${#graphics_export[@]} )); then
    firmware+=(--native-graphics-userspace "${turnip_activation[@]}")
fi
bash "$here/stage-uke-qtee-transport.sh" mount-tree/vendor "$rpm" "$trust" transport
bash "$here/stage-uke-qtee-policy.sh" mount-tree policy "${firmware[@]}" "${wireless_policy[@]}"
bash "$here/stage-uke-touch-input.sh" result/odm.img touch-input
for stage in transport policy touch-input; do (cd "$stage" && sha256sum --check --strict --status SHA256SUMS); done
native_graphics=null
turnip_storage=null
if (( ${#native[@]} )); then
    bash "$here/verify-uke-native-graphics-dlkm.sh" "${wireless_bundle[@]}" "$core" boot-modules/boot-modules.json \
        "$late_bundle" "$late_bundle_sha" late-verified
    firmware_manifest=$(sha256sum < policy/SHA256SUMS)
    native_graphics=$(jq -ec --arg firmware_manifest_sha256 "${firmware_manifest%% *}" \
        --argjson boot_modules "$boot_modules" '
        .late_modules += {$firmware_manifest_sha256} |
        if $boot_modules.activation != null then
            .late_modules += ($boot_modules | {activation, loader_init_sha256})
        else . end
    ' late-verified/logical-overlay.json)
    vendor_dlkm=late-verified/vendor_dlkm.img
    if (( ${#turnip_inputs[@]} )); then
        original_hash=$(jq -er '.images["vendor_dlkm.img"].sha256' <<< "$native_graphics")
        bash "$here/stage-uke-turnip-storage.sh" "$vendor_dlkm" "$original_hash" \
            "${turnip_inputs[@]}" "$verity" turnip
        (cd turnip; sha256sum --check --strict --status SHA256SUMS)
        turnip_storage=$(jq -ec '.turnip_storage + {egl_provider:"system-angle-vulkan"}' turnip/turnip-storage.json)
        native_graphics=$(jq -ec --slurpfile turnip turnip/turnip-storage.json \
            '.images += $turnip[0].images' <<< "$native_graphics")
        vendor_dlkm=turnip/vendor_dlkm.img
    fi
    mv -- "$vendor_dlkm" result/vendor_dlkm.img
fi
if [[ -v init_build ]]; then
    cp --reflink=auto --sparse=always -- "$stock_system" result/system.img
    chmod 0600 result/system.img
    bash "$here/stage-uke-system-init.sh" result/system.img "$init_build" system-init
fi
stock_udc=$(jq -er '.stock_usb_udc' "$lock")
udc=$(jq -er '.usb_udc' "$lock")
mkdir -p usb/vendor
awk -v stock="$stock_udc" -v native="$udc" -v turnip="${#turnip_activation[@]}" '
    /^vendor\.usb\.controller=/ {
        if ($0 != "vendor.usb.controller=" stock || ++usb_matches != 1) exit 1
        print "vendor.usb.controller=" native
        next
    }
    /^[[:space:]]*ro\.crypto\.metadata_init_delete_all_keys\.enabled[[:space:]]*=/ {
        if ($0 != "ro.crypto.metadata_init_delete_all_keys.enabled=true" || ++key_matches != 1) exit 1
        print "ro.crypto.metadata_init_delete_all_keys.enabled=false"
        next
    }
    turnip && /^[[:space:]]*vendor\.senemos\.turnip\.ready[[:space:]]*=/ { exit 1 }
    { print }
    END {
        if (usb_matches != 1 || key_matches != 1) exit 1
        if (turnip) print "vendor.senemos.turnip.ready=0"
    }
' mount-tree/vendor/build.prop > usb/vendor/build.prop
fstab=mount-tree/vendor/etc/fstab.qcom
hash=$(jq -er '.stock_vendor_fstab_sha256' "$lock")
printf '%s  %s\n' "$hash" "$fstab" | sha256sum --check --strict --status
mkdir -p storage/vendor/etc
awk '
    $1 == "/dev/block/bootdevice/by-name/persist" || $2 == "/mnt/vendor/persist" {
        if ($1 != "/dev/block/bootdevice/by-name/persist" || $2 != "/mnt/vendor/persist" ||
            $3 != "ext4" || $4 != "noatime,nosuid,nodev,barrier=1" || $5 != "wait,check" ||
            NF != 5 || ++matches != 1) exit 1
        print $1 "\t" $2 "\t" $3 "\tro,noload," $4 "\twait"
        next
    }
    { print }
    END { if (matches != 1) exit 1 }
' "$fstab" > storage/vendor/etc/fstab.qcom
cat platform-file-contexts policy/vendor/etc/selinux/vendor_file_contexts > file-contexts

source "$here/refresh-uke-axion-verity.sh"

for part in "${parts[@]}"; do
    image=$work/result/$part.img
    printf 'set_current_time @%s\n' "$epoch" > edit.debugfs
    : > expected.tsv
    mkdir "$part"
    firmware_dirs=()
    if [[ $part == vendor ]] && (( ${#native[@]} )); then
        printf 'u:object_r:vendor_firmware_file:s0\0' > firmware-directory.context
        debugfs -R 'ea_get -f stock-firmware.context /firmware security.selinux' "$image" 2>> debugfs.log
        cmp -- stock-firmware.context firmware-directory.context
        mapfile -t firmware_dirs < <(cd policy/vendor; find firmware/uke-native -type d -print | sort)
        [[ ${#firmware_dirs[@]} == $((6 + 2 * ${#wireless_activation[@]})) ]]
        if (( ${#wireless_activation[@]} )); then
            printf 'u:object_r:vendor_uke_wireless_mountpoint:s0\0' > firmware-mountpoint.context
        fi
        for directory in "${firmware_dirs[@]}"; do
            context=firmware-directory.context
            case "$directory" in
                firmware/uke-native/ath11k|firmware/uke-native/qca6750)
                    label=$(matchpathcon -n -f file-contexts -m dir "/vendor/$directory")
                    printf '%s\0' "$label" | cmp -- firmware-mountpoint.context -
                    context=firmware-mountpoint.context ;;
            esac
            printf 'mkdir /%s\nea_set -f %s /%s security.selinux\n' "$directory" "$context" "$directory"
            printf 'set_inode_field /%s uid 0\nset_inode_field /%s gid 0\nset_inode_field /%s mode 040755\n' \
                "$directory" "$directory" "$directory"
        done >> edit.debugfs
    fi
    for stage in transport policy touch-input usb storage boot-modules system-init; do
        [[ -d $stage/$part ]] || continue
        find "$stage/$part" -type f -printf '%P\n' | sort > entries
        while IFS= read -r path; do
            reference=$path
            case "$part/$path" in
                vendor/lib64/libminkadaptor.so|vendor/lib64/libqcomtee.so|vendor/lib64/libukeqtee-client.so)
                    reference=lib64/libminkdescriptor.so ;;
            esac
            if [[ $stage == touch-input ]]; then
                reference=$(awk -F '\t' -v target="$part/$path" '
                    $1 == target { print $2; matches++ }
                    END { if (matches != 1) exit 1 }
                ' touch-input/references.tsv)
                reference=${reference#odm/}
            fi
            context=$part/${path//\//_}.context
            if [[ $stage/$part/$path == policy/vendor/firmware/uke-native/* ]]; then
                label=$(matchpathcon -n -f file-contexts -m file "/$part/$path")
                expected_label=u:object_r:vendor_uke_native_firmware_file:s0
                case "$path" in
                    firmware/uke-native/regulatory.db|firmware/uke-native/regulatory.db.p7s)
                        (( ${#wireless_activation[@]} ))
                        expected_label=u:object_r:vendor_uke_wireless_mountpoint:s0 ;;
                esac
                [[ $label == "$expected_label" ]]
                printf '%s\0' "$label" > "$context"
                mode=0644
                uid=0
                gid=0
            else
                debugfs -R "stat /$reference" "$image" > inode 2>&1
                grep -q 'Links: 1 ' inode
                debugfs -R "ea_list /$reference" "$image" > attributes 2>&1
                [[ $(grep -c '^  ' attributes) == 1 ]]
                debugfs -R "ea_get -f $context /$reference security.selinux" "$image" 2>> debugfs.log
                [[ -s $context ]]
                mode=$(sed -nE 's/.* Type: regular +Mode: +([0-7]{4}) +Flags:.*/\1/p' inode)
                uid_gid=$(sed -nE 's/^User: +([0-9]+) +Group: +([0-9]+) +Project:.*/\1 \2/p' inode)
                read -r uid gid <<< "$uid_gid"
                [[ $mode =~ ^[0-7]{4}$ && $uid =~ ^[0-9]+$ && $gid =~ ^[0-9]+$ ]]
                if [[ $path == "$reference" ]]; then
                    printf 'rm /%s\n' "$path" >> edit.debugfs
                else
                    label=$(matchpathcon -n -f file-contexts "/$part/$path")
                    printf '%s\0' "$label" | cmp "$context" -
                fi
            fi
            source=$stage/$part/$path
            {
                printf 'write %s /%s\n' "$source" "$path"
                printf 'ea_set -f %s /%s security.selinux\n' "$context" "$path"
                printf 'set_inode_field /%s uid %s\n' "$path" "$uid"
                printf 'set_inode_field /%s gid %s\n' "$path" "$gid"
                printf 'set_inode_field /%s mode 010%s\n' "$path" "$mode"
            } >> edit.debugfs
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$source" "$path" "$context" "$mode" "$uid" "$gid" >> expected.tsv
        done < entries
    done
    [[ -s expected.tsv ]]
    if [[ $part == vendor ]] && (( ${#wireless_activation[@]} )); then
        jq -er '.remove | keys[] | ltrimstr("vendor/") |
            if test("^etc/(init|vintf/manifest)/[A-Za-z0-9._-]+$") then "rm /" + . else error("invalid removal path") end
        ' "$profile/wireless-config-lock.json" >> edit.debugfs
    fi
    debugfs -w -f edit.debugfs "$image" >> debugfs.log 2>&1
    while IFS=$'\t' read -r source path context mode uid gid; do
        rm -f readback readback.context
        debugfs -R "dump /$path readback" "$image" 2>> debugfs.log
        debugfs -R "ea_get -f readback.context /$path security.selinux" "$image" 2>> debugfs.log
        debugfs -R "stat /$path" "$image" > inode 2>&1
        cmp readback "$source"
        cmp readback.context "$context"
        grep -Eq "Type: regular +Mode: +$mode " inode
        grep -Eq "User: +$uid +Group: +$gid " inode
    done < expected.tsv
    for directory in "${firmware_dirs[@]}"; do
        debugfs -R "stat /$directory" "$image" > inode 2>> debugfs.log
        grep -Eq 'Type: directory +Mode: +0755 ' inode
        grep -Eq 'User: +0 +Group: +0 ' inode
        debugfs -R "ea_get -f readback-directory.context /$directory security.selinux" "$image" 2>> debugfs.log
        case "$directory" in
            firmware/uke-native/ath11k|firmware/uke-native/qca6750)
                cmp -- readback-directory.context firmware-mountpoint.context ;;
            *) cmp -- readback-directory.context firmware-directory.context ;;
        esac
        rm -f readback-directory.context
    done
    if [[ $part == vendor && $graphics_userspace != null ]]; then
        bash "$here/apply-uke-native-graphics-config.sh" "$image" graphics-userspace file-contexts "$epoch"
    fi
    e2fsck -fn "$image"
    refresh_verity "$image" "$part"
done
if [[ $graphics_userspace != null ]] || (( ${#wireless_activation[@]} )); then
    read_device_configuration final-config
fi
if [[ $graphics_userspace != null ]]; then
    bash "$here/verify-uke-native-graphics-config.sh" final-config graphics-userspace
fi
if (( ${#wireless_activation[@]} )); then
    bash "$here/verify-uke-wireless-config.sh" native final-config
fi

vendor=$(sha256sum < result/vendor.img)
odm=$(sha256sum < result/odm.img)
vendor_props=$(sha256sum < usb/vendor/build.prop)
vendor_fstab=$(sha256sum < storage/vendor/etc/fstab.qcom)
system_companion=null
system_root=
if [[ -v init_build ]]; then
    system_hash=$(sha256sum < result/system.img)
    system_root=$(<system.digest)
    system_companion=$(jq -c --arg system_sha256 "${system_hash%% *}" \
        --slurpfile init system-init/init-build.json '
        {release_id, boot_sha256, $system_sha256, init_sha256:$init[0].init_sha256}
    ' boot-modules/boot-modules.json)
fi
jq -n --slurpfile stock "$lock" --slurpfile transport transport/qtee-provenance.json \
    --arg vendor "${vendor%% *}" --arg odm "${odm%% *}" \
    --argjson boot_modules "$boot_modules" --argjson system_companion "$system_companion" --arg system_root "$system_root" \
    --argjson init_rpm "$init_rpm" --argjson native_graphics "$native_graphics" \
    --argjson graphics_userspace "$graphics_userspace" \
    --argjson turnip_storage "$turnip_storage" \
    --arg vendor_build_prop_sha256 "${vendor_props%% *}" \
    --arg vendor_fstab_sha256 "${vendor_fstab%% *}" \
    --arg vendor_root "$(<vendor.digest)" --arg odm_root "$(<odm.digest)" '
    $stock[0] | {schema_version, ota_sha256, stock_images, usb_udc,
        transport_rpm_sha256:$transport[0].transport_rpm_sha256,
        persist_mount:{path:"/mnt/vendor/persist", readonly:true, journal_replay:false,
                       fsck:false, fstab_sha256:$vendor_fstab_sha256},
        metadata_key_init:{delete_all_keys:false, vendor_build_prop_sha256:$vendor_build_prop_sha256},
        images:{"vendor.img":{sha256:$vendor, verity_root_digest:$vendor_root},
                "odm.img":{sha256:$odm, verity_root_digest:$odm_root}}} |
    if $boot_modules != null then . + {$boot_modules} else . end |
    if $system_companion != null then . + {$system_companion} |
        .images["system.img"] = {sha256:$system_companion.system_sha256, verity_root_digest:$system_root} else . end |
    if $init_rpm != null then . + {$init_rpm} else . end |
    if $native_graphics != null then .images += $native_graphics.images |
        .late_modules = $native_graphics.late_modules |
        if $native_graphics.wireless_firmware != null then
            .wireless_firmware = ($native_graphics.wireless_firmware + {wifi_service_mode:"native-nl80211"}) else . end
        else . end |
    if $graphics_userspace != null then . + {$graphics_userspace} else . end |
    if $turnip_storage != null then . + {$turnip_storage} else . end
' > result/logical-images.json
if (( ${#native[@]} )); then parts+=(vendor_dlkm); fi
(cd result && sha256sum "${parts[@]/%/.img}" logical-images.json > SHA256SUMS)
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

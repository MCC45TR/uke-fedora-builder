#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare the pinned AxionOS vendor and ODM images for shared boot AVB.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077
[[ $# == 6 || $# == 7 || $# == 9 || $# == 10 ]] || {
    printf 'Usage: %s STOCK_IMAGES PLATFORM_POLICY_TREE QTEE_RPM COPR_TRUST_DB VERITYSETUP NEW_OUTPUT [SHARED_BOOT_CORE_RPM [STOCK_SYSTEM_IMAGE INIT_BUILD_DIRECTORY_OR_RPM [INIT_RPM_SHA256]]]\n' "${0##*/}" >&2
    exit 64
}
stock=$(realpath -e -- "$1")
platform=$(realpath -e -- "$2")
rpm=$(realpath -e -- "$3")
trust=$(realpath -e -- "$4")
verity=$(realpath -e -- "$5")
output=$(realpath -m -- "$6")
core=
if [[ $# -ge 7 ]]; then core=$(realpath -e -- "$7"); fi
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
bash "$here/stage-uke-qtee-transport.sh" mount-tree/vendor "$rpm" "$trust" transport
bash "$here/stage-uke-qtee-policy.sh" mount-tree policy
for stage in transport policy; do (cd "$stage" && sha256sum --check --strict --status SHA256SUMS); done
boot_modules=null
if [[ -n $core ]]; then
    bash "$here/stage-uke-boot-modules.sh" mount-tree/vendor "$core" "$trust" boot-modules
    boot_modules=$(jq -ec . boot-modules/boot-modules.json)
fi
if [[ -v init_build ]]; then
    cp --reflink=auto --sparse=always -- "$stock_system" result/system.img
    chmod 0600 result/system.img
    bash "$here/stage-uke-system-init.sh" result/system.img "$init_build" system-init
fi
stock_udc=$(jq -er '.stock_usb_udc' "$lock")
udc=$(jq -er '.usb_udc' "$lock")
mkdir -p usb/vendor
awk -v stock="$stock_udc" -v native="$udc" '
    /^vendor\.usb\.controller=/ {
        if ($0 != "vendor.usb.controller=" stock || ++matches != 1) exit 1
        print "vendor.usb.controller=" native
        next
    }
    { print }
    END { if (matches != 1) exit 1 }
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

refresh_verity() {
    local image=$1 part=$2
    local tree_offset tree_bytes fec_offset fec_bytes salt old_digest vbmeta_offset descriptor_offset
    local auth_bytes partition_bytes salt_bytes digest_bytes digest_offset digest image_bytes number
    image_bytes=$(stat -c %s "$image")
    avbtool info_image --image "$image" > descriptor
    grep -Eq '^Algorithm: +NONE$' descriptor
    grep -Eq "^ +Partition Name: +$part$" descriptor
    grep -Eq '^ +FEC num roots: +2$' descriptor
    grep -Eq '^ +Hash Algorithm: +sha256$' descriptor
    grep -Eq '^ +Data Block Size: +4096 bytes$' descriptor
    grep -Eq '^ +Hash Block Size: +4096 bytes$' descriptor
    tree_offset=$(sed -nE 's/^ +Tree Offset: +([0-9]+)$/\1/p' descriptor)
    tree_bytes=$(sed -nE 's/^ +Tree Size: +([0-9]+) bytes$/\1/p' descriptor)
    fec_offset=$(sed -nE 's/^ +FEC offset: +([0-9]+)$/\1/p' descriptor)
    fec_bytes=$(sed -nE 's/^ +FEC size: +([0-9]+) bytes$/\1/p' descriptor)
    salt=$(sed -nE 's/^ +Salt: +([a-f0-9]{64})$/\1/p' descriptor)
    old_digest=$(sed -nE 's/^ +Root Digest: +([a-f0-9]{64})$/\1/p' descriptor)
    vbmeta_offset=$(sed -nE 's/^VBMeta offset: +([0-9]+)$/\1/p' descriptor)
    for number in "$tree_offset" "$tree_bytes" "$fec_offset" "$fec_bytes" "$vbmeta_offset"; do
        [[ $number =~ ^[0-9]{1,10}$ ]]
    done
    [[ $salt =~ ^[0-9a-f]{64}$ && $old_digest =~ ^[0-9a-f]{64}$ ]]
    ((tree_offset % 4096 == 0 && fec_offset == tree_offset + tree_bytes &&
      fec_offset + fec_bytes <= vbmeta_offset))
    # An unsigned footer embeds the AVB0 header and a leading hashtree descriptor.
    [[ $(dd if="$image" iflag=skip_bytes,count_bytes skip="$vbmeta_offset" count=4 status=none) == AVB0 ]]
    read -r auth_bytes < <(od -An -t u8 -j "$((vbmeta_offset + 12))" -N8 --endian=big "$image")
    read -r descriptor_offset < <(od -An -t u8 -j "$((vbmeta_offset + 96))" -N8 --endian=big "$image")
    [[ $auth_bytes == 0 && $descriptor_offset == 0 ]]
    descriptor_offset=$((vbmeta_offset + 256))
    [[ $(od -An -t u8 -j "$descriptor_offset" -N8 --endian=big "$image" | tr -d ' ') == 1 ]]
    # The variable fields follow the 180-byte AvbHashtreeDescriptor record.
    read -r partition_bytes salt_bytes digest_bytes < <(
        od -An -t u4 -j "$((descriptor_offset + 104))" -N12 --endian=big "$image")
    [[ $partition_bytes == "${#part}" && $salt_bytes == 32 && $digest_bytes == 32 ]]
    digest_offset=$((descriptor_offset + 180 + partition_bytes + salt_bytes))
    [[ $(dd if="$image" iflag=skip_bytes,count_bytes skip="$digest_offset" count=32 status=none |
        xxd -p -c32) == "$old_digest" ]]
    rm -f verity-tree verity-fec
    truncate -s "$tree_bytes" verity-tree
    truncate -s "$fec_bytes" verity-fec
    "$verity" --no-superblock --format=1 --data-blocks="$((tree_offset / 4096))" \
        --data-block-size=4096 --hash-block-size=4096 --hash=sha256 --salt="$salt" \
        --fec-roots=2 --fec-device="$PWD/verity-fec" format "$image" "$PWD/verity-tree" > verity.log
    [[ $(stat -c %s verity-tree) == "$tree_bytes" && $(stat -c %s verity-fec) == "$fec_bytes" ]]
    digest=$(sed -nE 's/^Root hash:[[:space:]]+([0-9a-f]{64})$/\1/p' verity.log)
    [[ $digest =~ ^[0-9a-f]{64}$ ]]
    dd if=verity-tree of="$image" oflag=seek_bytes seek="$tree_offset" conv=notrunc status=none
    dd if=verity-fec of="$image" oflag=seek_bytes seek="$fec_offset" conv=notrunc status=none
    printf '%s' "$digest" | xxd -r -p | dd of="$image" oflag=seek_bytes seek="$digest_offset" conv=notrunc status=none
    [[ $(stat -c %s "$image") == "$image_bytes" ]]
    avbtool verify_image --image "$image"
    printf '%s\n' "$digest" > "$part.digest"
}

for part in "${parts[@]}"; do
    image=$work/result/$part.img
    printf 'set_current_time @%s\n' "$epoch" > edit.debugfs
    : > expected.tsv
    mkdir "$part"
    for stage in transport policy usb storage boot-modules system-init; do
        [[ -d $stage/$part ]] || continue
        find "$stage/$part" -type f -printf '%P\n' | sort > entries
        while IFS= read -r path; do
            reference=$path
            case "$part/$path" in
                vendor/lib64/libminkadaptor.so|vendor/lib64/libqcomtee.so|vendor/lib64/libukeqtee-client.so)
                    reference=lib64/libminkdescriptor.so ;;
            esac
            context=$part/${path//\//_}.context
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
    e2fsck -fn "$image"
    refresh_verity "$image" "$part"
done

vendor=$(sha256sum < result/vendor.img)
odm=$(sha256sum < result/odm.img)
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
    --argjson init_rpm "$init_rpm" \
    --arg vendor_fstab_sha256 "${vendor_fstab%% *}" \
    --arg vendor_root "$(<vendor.digest)" --arg odm_root "$(<odm.digest)" '
    $stock[0] | {schema_version, ota_sha256, stock_images, usb_udc,
        transport_rpm_sha256:$transport[0].transport_rpm_sha256,
        persist_mount:{path:"/mnt/vendor/persist", readonly:true, journal_replay:false,
                       fsck:false, fstab_sha256:$vendor_fstab_sha256},
        images:{"vendor.img":{sha256:$vendor, verity_root_digest:$vendor_root},
                "odm.img":{sha256:$odm, verity_root_digest:$odm_root}}} |
    if $boot_modules != null then . + {$boot_modules} else . end |
    if $system_companion != null then . + {$system_companion} |
        .images["system.img"] = {sha256:$system_companion.system_sha256, verity_root_digest:$system_root} else . end |
    if $init_rpm != null then . + {$init_rpm} else . end
' > result/logical-images.json
(cd result && sha256sum "${parts[@]/%/.img}" logical-images.json > SHA256SUMS)
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

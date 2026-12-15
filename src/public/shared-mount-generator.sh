#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Enable optional, PC-provisioned boot filesystems on the separate Fedora root.
set -euo pipefail
export LC_ALL=C

shared_fedora_boot() {
    local command_line=$1 token roots=0 profiles=0
    local -a tokens
    read -r -a tokens <<< "$command_line"
    for token in "${tokens[@]}"; do
        case $token in
            root=PARTLABEL=linux) roots=$((roots+1)) ;;
            root=*) return 1 ;;
            senemos.boot=shared-v1) profiles=$((profiles+1)) ;;
            senemos.boot=*) return 1 ;;
        esac
    done
    ((roots == 1 && profiles == 1))
}

partition_name() {
    awk -F= '
        $1=="PARTNAME" { hits++; name=$2 }
        END { if (hits!=1 || name=="") exit 1; print name }
    ' "$1/uevent"
}

optional_partition() {
    local disk=$1 role=$2 part label match=
    for part in "$disk"/*; do
        [[ -f $part/partition ]] || continue
        if ! label=$(partition_name "$part"); then
            if grep -Fxq "PARTNAME=$role" "$part/uevent"; then return 1; fi
            continue
        fi
        [[ $label == "$role" ]] || continue
        [[ -z $match ]] || return 1
        match=$part
    done
    [[ -n $match ]] && printf '%s\n' "$match"
}

mounted_fedora_disk() {
    local number sys label
    number=$(awk '
        $5=="/" {
            roots++
            for (i=7;i<NF;i++) if ($i=="-" && $(i+1)=="ext4") device=$3
        }
        END { if (roots!=1 || device !~ /^[0-9]+:[0-9]+$/) exit 1; print device }
    ' /proc/self/mountinfo) || return
    sys=$(readlink -e "/sys/dev/block/$number") || return
    if [[ $sys == /sys/devices/virtual/block/dm-* ]]; then
        local mapped slave uuid extra
        read -r mapped slave uuid extra </run/uke-hwkm-active || return 1
        [[ $mapped == "$number" && $slave =~ ^[0-9]+:[0-9]+$ && $uuid =~ ^[a-f0-9]{32}$ && -z $extra &&
           $(<"$sys/dm/name") == uke-root && $(<"$sys/dm/uuid") == "CRYPT-LUKS2-$uuid-uke-root" ]] || return 1
        local -a children=("$sys"/slaves/*)
        [[ ${#children[@]} == 1 && $(<"${children[0]}/dev") == "$slave" ]] || return 1
        sys=$(readlink -e "${children[0]}") || return 1
    fi
    case $sys in /sys/devices/*/1d84000.ufshc/*/block/*/*) ;; *) return 1 ;; esac
    label=$(partition_name "$sys") || return
    [[ $label == linux ]] && dirname -- "$sys"
}

partition_device() {
    local part=$1 name major minor number
    name=${part##*/}
    [[ $name =~ ^[a-zA-Z0-9]+$ && -b /dev/$name ]] || return 1
    read -r major minor < <(stat -Lc '%t %T' "/dev/$name") || return
    [[ $major =~ ^[[:xdigit:]]{1,8}$ && $minor =~ ^[[:xdigit:]]{1,8}$ ]] || return 1
    number=$((16#$major)):$((16#$minor))
    [[ $(readlink -e "/sys/dev/block/$number") == "$part" ]] || return 1
    printf '/dev/%s\n' "$name"
}

boot_filesystem_ready() {
    local filesystem=$1 signature=$2 uuid=${3:-}
    awk -F= -v filesystem="$filesystem" -v uuid="$uuid" '
        $1=="TYPE" { types++; type=$2 }
        $1=="LABEL" { labels++; label=$2 }
        $1=="UUID" { ids++; id=$2 }
        $1=="VERSION" { versions++; version=$2 }
        END {
            if (types!=1 || labels!=1 || type!=filesystem) exit 1
            if (filesystem=="ext4") {
                if (label!="UKE_BOOT" || ids!=1 || id!=uuid) exit 1
            } else if (label!="UKE_ESP" || versions!=1 || version!="FAT32") exit 1
        }
    ' <<< "$signature"
}

emit_mount() {
    local out=$1 unit=$2 device=$3 where=$4 filesystem=$5 options=$6
    mkdir -p -- "$out/local-fs.target.wants"
    (
        set -o noclobber
        printf '[Unit]\nBefore=local-fs.target\n\n[Mount]\nWhat=%s\nWhere=%s\nType=%s\nOptions=%s\n' \
            "$device" "$where" "$filesystem" "$options" > "$out/$unit"
    ) || return
    ln -sfn -- "../$unit" "$out/local-fs.target.wants/$unit"
}

main() {
    [[ $# == 3 && -d $3 ]] || return 1
    shared_fedora_boot "$(</proc/cmdline)" || return 0
    local disk part device signature uuid
    disk=$(mounted_fedora_disk) || return 0
    if [[ -f /usr/lib/senemos/shared-boot/boot-filesystem.uuid ]] &&
       read -r uuid < /usr/lib/senemos/shared-boot/boot-filesystem.uuid &&
       [[ $uuid =~ ^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$ ]] &&
       part=$(optional_partition "$disk" linux_boot) &&
       device=$(partition_device "$part") &&
       signature=$(blkid -p -o export "$device") &&
       boot_filesystem_ready ext4 "$signature" "$uuid"; then
        emit_mount "$3" boot.mount "$device" /boot ext4 defaults
        if [[ -f /usr/lib/systemd/system/systemd-growfs@.service ]]; then
            mkdir -p "$3/systemd-growfs@boot.service.d"
            printf '[Unit]\nBefore=local-fs.target boot-efi.mount\n' \
                > "$3/systemd-growfs@boot.service.d/50-uke-boot.conf"
            ln -sfn /usr/lib/systemd/system/systemd-growfs@.service \
                "$3/local-fs.target.wants/systemd-growfs@boot.service"
        fi
    fi
    if part=$(optional_partition "$disk" esp) &&
       device=$(partition_device "$part") &&
       signature=$(blkid -p -o export "$device") &&
       boot_filesystem_ready vfat "$signature"; then
        emit_mount "$3" boot-efi.mount "$device" /boot/efi vfat umask=0077,nodev,nosuid,noexec
    fi
    return 0
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi

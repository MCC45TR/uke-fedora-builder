#!/usr/bin/env bash
# Populate a new regular-file image from a genuinely owned staging tree.
# COPR callers run this inside the SDK guest, never under fake host ownership.
public_root_fstab_entry() {
    awk '
        $1 !~ /^#/ && $2 == "/" { entry=$0; count++ }
        END { if (count != 1) exit 1; print entry }
    ' "$@"
}

public_ext4_uuid_valid() {
    [[ $1 =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ &&
       $1 != 00000000-0000-0000-0000-000000000000 ]]
}

public_ext4_verify_root_uuid() {
    public_ext4_uuid_valid "$2" && [[ $(blkid -p -s UUID -o value "$1") == "$2" ]]
}

public_fastboot_verify_root() {
    local image=$1 uuid=$2 entry source
    if [[ -n $uuid ]]; then
        public_ext4_verify_root_uuid "$image" "$uuid" || return
        source=UUID=$uuid
    else
        source=PARTLABEL=userdata
    fi
    entry=$(debugfs -R 'cat /etc/fstab' "$image" | public_root_fstab_entry) || return
    [[ $entry == "$source / ext4 defaults,noatime,x-systemd.growfs 0 0" ]]
}

public_ext4_populate() {
    local image=$1 root=$2 size=$3 labeler=$4 owner mode entry source uuid=
    local -a uuid_option=()
    [[ $(id -u) == 0 && -d $root && ! -L $root && -x $labeler && ! -L $labeler ]] || return 1
    [[ $size =~ ^[1-9][0-9]{3,6}$ && ! -e $image && ! -L $image ]] || return 1
    ((size <= 65536)) || return 1
    [[ -s $root/etc/selinux/targeted/contexts/files/file_contexts ]] || return 1
    owner=$(stat -c '%u:%g' "$root") || return
    mode=$(stat -c '%a' "$root") || return
    [[ $owner =~ ^[0-9]+:[0-9]+$ && $mode =~ ^[0-7]{3,4}$ ]] || return 1
    if [[ -e $root/etc/fstab ]] && grep -Eq '^[[:blank:]]*UUID=[^[:blank:]]*[[:blank:]]+/[[:blank:]]' "$root/etc/fstab"; then
        entry=$(public_root_fstab_entry "$root/etc/fstab") || return
        read -r source _ <<< "$entry"
        uuid=${source#UUID=}
        public_ext4_uuid_valid "$uuid" || return
        uuid_option=(-U "$uuid")
    fi
    truncate -s "${size}M" "$image" || return
    [[ -f $image && ! -L $image ]] || return 1
    # Preserve real root inode metadata as well as the populated descendants.
    # mke2fs copies xattrs by default; the labeler independently checks capabilities.
    mke2fs -q -F -t ext4 -b 4096 -L UKE_LINUX "${uuid_option[@]}" \
        -E "root_owner=$owner,root_perms=0$mode,lazy_itable_init=0,lazy_journal_init=0" \
        -d "$root" "$image" || return
    if [[ -n $uuid ]]; then public_ext4_verify_root_uuid "$image" "$uuid" || return; fi
    "$labeler" apply "$image" "$root" "$root/etc/selinux/targeted/contexts/files/file_contexts" || return
    "$labeler" verify "$image" "$root" "$root/etc/selinux/targeted/contexts/files/file_contexts"
}

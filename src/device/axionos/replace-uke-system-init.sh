# SPDX-License-Identifier: MIT
# Private helper for prepare-uke-gms-system.sh. The caller stages a private
# copy of the pinned filesystem and an admitted init in its working directory.
replace_uke_system_init() {
    local epoch=$1
    [[ $epoch == 1230768000 && -f system.img && ! -L system.img && -f init && ! -L init ]]
    [[ $(stat -c %h system.img) == 1 && $(stat -c %s system.img) == 790134784 ]]
    [[ $(stat -c %s init) -gt 0 && $(stat -c %s init) -le 5038080 ]]
    printf 'u:object_r:init_exec:s0\0' > expected.label
    check_inode() {
        local phase=$1
        debugfs -R 'stat /system/bin/init' system.img > "$phase.stat" 2>>debugfs.log
        grep -Eq 'Type: regular +Mode: +0755 ' "$phase.stat"
        grep -Eq 'User: +0 +Group: +2000 +Project: +0 ' "$phase.stat"
        grep -Eq '^Links: 1 ' "$phase.stat"
        debugfs -R 'ea_list /system/bin/init' system.img > "$phase.xattrs" 2>>debugfs.log
        [[ $(grep -c '^  ' "$phase.xattrs") == 1 ]]
        debugfs -R "ea_get -f $phase.label /system/bin/init security.selinux" system.img 2>>debugfs.log
        cmp "$phase.label" expected.label
    }
    check_inode before
    cat > edit.commands <<COMMANDS
set_current_time @$epoch
rm /system/bin/init
write init /system/bin/init
ea_set -f expected.label /system/bin/init security.selinux
set_inode_field /system/bin/init uid 0
set_inode_field /system/bin/init gid 2000
set_inode_field /system/bin/init mode 0100755
COMMANDS
    E2FSPROGS_FAKE_TIME=$epoch debugfs -w -f edit.commands system.img >>debugfs.log 2>&1
    check_inode after
    debugfs -R 'dump /system/bin/init extracted' system.img 2>>debugfs.log
    cmp init extracted
    e2fsck -fn system.img >fsck.log 2>&1
}

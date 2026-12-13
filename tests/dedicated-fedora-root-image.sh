#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Requires host FUSE and e2fsprogs. All images are disposable regular files.
set -Eeuo pipefail
export LC_ALL=C
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
prepare=$repo/src/image/stage-dedicated-fedora-root.sh
work=$(mktemp -d -- "${TMPDIR:-$PWD}/.uke-migration-fixture.XXXXXXXX")
trap 'find "$work" -xdev -depth -delete' EXIT
cd -- "$work"

mkdir -p tree/etc tree/home/fixture
cat > tree/etc/fstab <<'EOF'
PARTLABEL=userdata / ext4 defaults,noatime,x-systemd.growfs 0 0
PARTLABEL=persist /mnt/vendor/persist ext4 ro,noload,nodev,nosuid,noexec,nofail 0 0
EOF
chmod 0640 tree/etc/fstab
printf 'Preserved Fedora user data\n' > tree/home/fixture/data
ln tree/home/fixture/data tree/home/fixture/alias
truncate -s 80M userdata.ext4
mke2fs -F -q -b 4096 -t ext4 -L UKE_LINUX -d tree userdata.ext4
debugfs -w -R 'set_inode_field /etc/fstab uid 123' userdata.ext4
debugfs -w -R 'set_inode_field /etc/fstab gid 456' userdata.ext4
debugfs -w -R 'ea_set /etc/fstab security.selinux system_u:object_r:etc_t:s0' userdata.ext4
debugfs -w -R 'ea_set /home/fixture/data user.fixture preserved' userdata.ext4
sha256sum userdata.ext4 > original.sha256

target_bytes=$((40 * 1024 * 1024))
bash "$prepare" userdata.ext4 "$target_bytes" linux.ext4
sha256sum -c original.sha256
[[ $(stat -c %s linux.ext4) == "$target_bytes" ]]
[[ $(blkid -p -s LABEL -o value linux.ext4) == UKE_LINUX ]]
[[ $(blkid -p -s UUID -o value linux.ext4) != "$(blkid -p -s UUID -o value userdata.ext4)" ]]

sed 's/PARTLABEL=userdata/PARTLABEL=linux/;s/,x-systemd.growfs//' tree/etc/fstab > expected-fstab
debugfs -R 'cat /etc/fstab' linux.ext4 | cmp - expected-fstab
debugfs -R 'stat /etc/fstab' linux.ext4 > fstab-stat
grep -Eq 'Mode:[[:space:]]+0640' fstab-stat
grep -Eq 'User:[[:space:]]+123[[:space:]]+Group:[[:space:]]+456' fstab-stat
debugfs -R 'ea_list /etc/fstab' linux.ext4 | grep -F 'system_u:object_r:etc_t:s0'
debugfs -R 'cat /home/fixture/data' linux.ext4 | cmp - tree/home/fixture/data
debugfs -R 'cat /home/fixture/alias' linux.ext4 | cmp - tree/home/fixture/data
debugfs -R 'stat /home/fixture/data' linux.ext4 | grep -E '^Links: 2[[:space:]]'
debugfs -R 'ea_list /home/fixture/data' linux.ext4 | grep -F 'user.fixture (9) = "preserved"'

reject() {
    if bash "$prepare" "$1" "$2" rejected.ext4 > refusal.log 2>&1; then
        printf 'Unexpected Fedora root image acceptance\n' >&2
        exit 1
    fi
    [[ ! -e rejected.ext4 ]]
}
reject userdata.ext4 16384
ln -s userdata.ext4 input-link
reject input-link "$target_bytes"
cp --reflink=auto --sparse=always userdata.ext4 dirty.ext4
debugfs -w -R 'feature needs_recovery' dirty.ext4
reject dirty.ext4 "$target_bytes"
grep -F 'The offline Fedora source must have a clean filesystem and journal' refusal.log
printf 'PARTLABEL=metadata /mnt/metadata ext4 defaults 0 0\n' >> tree/etc/fstab
truncate -s 80M unsafe.ext4
mke2fs -F -q -b 4096 -t ext4 -L UKE_LINUX -d tree unsafe.ext4
reject unsafe.ext4 "$target_bytes"
grep -F 'a separate entry refers to Android userdata or metadata' refusal.log
sed -i '$d' tree/etc/fstab
source_uuid=5aa10000-0000-4000-8000-000000000123
printf '/dev/disk/by-uuid/%s /mnt/old-root ext4 defaults,x-systemd.growfs 0 2\n' "$source_uuid" >> tree/etc/fstab
truncate -s 80M alias.ext4
mke2fs -F -q -b 4096 -t ext4 -L UKE_LINUX -U "$source_uuid" -d tree alias.ext4
sha256sum alias.ext4 > alias.sha256
reject alias.ext4 "$target_bytes"
grep -F 'a separate entry refers to the Fedora source filesystem' refusal.log
sha256sum -c alias.sha256
sha256sum -c original.sha256

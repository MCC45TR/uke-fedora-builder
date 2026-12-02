#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
prepare=$repo/src/image/stage-dedicated-root-fstab.sh
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
cd -- "$work"

cat > userdata <<'EOF'
# Fedora fstab
PARTLABEL=userdata / ext4 defaults,noatime,x-systemd.growfs 0 0  # existing root
  PARTLABEL=persist /mnt/vendor/persist ext4 ro,noload,nodev,nosuid,noexec,nofail 0 0

EOF
sed 's/^PARTLABEL=userdata/PARTLABEL=linux/;s/,x-systemd.growfs / /' userdata > expected
bash "$prepare" userdata dedicated
cmp expected dedicated
bash "$prepare" dedicated repeated
cmp dedicated repeated

printf 'LABEL="UKE_LINUX" / ext4 x-systemd.growfs\n' > label
bash "$prepare" label labeled-output
grep -Fx 'PARTLABEL=linux / ext4 defaults 0 0' labeled-output

reject() {
    if bash "$prepare" "$1" refused > /dev/null 2>&1; then
        printf 'Unexpected migration fstab acceptance for %s\n' "$1" >&2
        exit 1
    fi
    [[ ! -e refused ]]
}
cat userdata userdata > ambiguous
reject ambiguous
sed '/ \/ ext4 /d' userdata > absent
reject absent
sed 's/ \/ ext4 / \/ f2fs /' userdata > wrong-filesystem
reject wrong-filesystem
sed 's/^PARTLABEL=userdata/UUID=unproven/' userdata > unknown-root
reject unknown-root
sed 's/x-systemd.growfs/x-systemd.makefs/' userdata > formatting-root
reject formatting-root
cp userdata android-mount
printf '/dev/block/bootdevice/by-name/metadata /mnt/other f2fs defaults 0 0\n' >> android-mount
reject android-mount
ln -s userdata symlink
reject symlink
if bash "$prepare" userdata dedicated; then exit 1; fi
cmp expected dedicated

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
    local input=$1
    shift
    if bash "$prepare" "$input" refused "$@" > /dev/null 2>&1; then
        printf 'Unexpected migration fstab acceptance for %s\n' "$input" >&2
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

source_uuid=5aa10000-0000-4000-8000-000000000123
sed "s/^PARTLABEL=userdata/UUID=\"${source_uuid^^}\"/" userdata > uuid-root
bash "$prepare" uuid-root uuid-output "$source_uuid"
cmp expected uuid-output
reject uuid-root
reject uuid-root 5aa10000-0000-4000-8000-000000000124
for locator in "UUID=\"${source_uuid^^}\"" "/dev/disk/by-uuid/$source_uuid" \
    LABEL=UKE_LINUX /dev/disk/by-label/UKE_LINUX /dev/disk/by-label/metadata; do
    cp -- userdata duplicate-source
    printf '%s /mnt/old-root ext4 defaults,x-systemd.growfs 0 2\n' "$locator" >> duplicate-source
    reject duplicate-source "$source_uuid"
done
cp -- userdata unrelated-uuid
printf '%s /mnt/other ext4 defaults 0 0\n' 'UUID=5aa10000-0000-4000-8000-000000000124' >> unrelated-uuid
bash "$prepare" unrelated-uuid unrelated-output "$source_uuid"
tail -n 1 unrelated-uuid | cmp - <(tail -n 1 unrelated-output)

ln -s userdata symlink
reject symlink
if bash "$prepare" userdata dedicated; then exit 1; fi
cmp expected dedicated

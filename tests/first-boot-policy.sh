#!/usr/bin/env bash
# Real EXT4 metadata growth on a private regular file, never a host block device.
set -Eeuo pipefail
builder=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=../src/public/first-boot-policy.sh
# shellcheck disable=SC1091
source "$builder/src/public/first-boot-policy.sh"
# shellcheck source=../src/public/ext4-filesystem.sh
# shellcheck disable=SC1091
source "$builder/src/public/ext4-filesystem.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
reject() { if "$@" > "$work/rejected" 2>&1; then echo "Incomplete root capacity accepted: $*" >&2; exit 1; fi; }
public_ext4_full_capacity 8589934592 2097152 4096 > /dev/null
public_ext4_full_capacity 549755813888 134217728 4096 > /dev/null
reject public_ext4_full_capacity 549755813888 2097152 4096
reject public_ext4_full_capacity 8589934592 2097153 4096
reject public_ext4_full_capacity 0 1 4096
reject public_ext4_full_capacity 999999999999999999999999 1 4096
reject public_ext4_full_capacity 8589934592 2097152 0
reject public_ext4_full_capacity '1; exit 0' 1 4096
# Use the real distribution formatter: its aligned MAJ:MIN column contains
# padding even with --noheadings. A mocked unpadded string misses this failure.
printf '10 1 8:32 / / rw,relatime - ext4 /dev/sda32 rw\n' > "$work/mountinfo"
aligned=$(findmnt -kn -F "$work/mountinfo" -o MAJ:MIN /)
raw=$(findmnt -krn -F "$work/mountinfo" -o MAJ:MIN /)
[[ $aligned != "$raw" && $raw == 8:32 ]]
[[ ! $aligned =~ ^[0-9]+:[0-9]+$ && $raw =~ ^[0-9]+:[0-9]+$ ]]
public_capacity_command > "$work/capacity-command"
grep -Fxq "devno=\$(findmnt -rn -o MAJ:MIN /)" "$work/capacity-command"
grep -Fxq "test \"\$(findmnt -rn -o FSTYPE /)\" = ext4" "$work/capacity-command"
truncate -s 32M "$work/ext4.raw"
uuid=05c76449-4492-4909-a798-2e18367307c6
mkdir -p "$work/image-root/etc"
fstab=$work/image-root/etc/fstab
printf 'UUID=%s / ext4 defaults,noatime,x-systemd.growfs 0 0\n' "$uuid" > "$fstab"
mkfs.ext4 -q -F -L UKE_LINUX -U "$uuid" -d "$work/image-root" "$work/ext4.raw"
public_fastboot_verify_root "$work/ext4.raw" "$uuid"
reject public_fastboot_verify_root "$work/ext4.raw" 05c76449-4492-4909-a798-2e18367307c7
reject public_fastboot_verify_root "$work/ext4.raw" ''
generator=/usr/lib/systemd/system-generators/systemd-fstab-generator
for part in userdata linux; do
    generated=$work/$part
    mkdir -p "$generated"/{normal,early,late}
    SYSTEMD_FSTAB="$fstab" SYSTEMD_PROC_CMDLINE="root=PARTLABEL=$part rw" SYSTEMD_SYSFS_CHECK=0 SYSTEMD_IN_INITRD=0 \
        "$generator" "$generated/normal" "$generated/early" "$generated/late"
    grep -Fxq "What=/dev/disk/by-uuid/$uuid" "$generated/normal/-.mount"
    [[ -L $generated/normal/-.mount.wants/systemd-growfs-root.service ]]
done
printf 'retained payload\n' > "$work/payload"
debugfs -w -R "write $work/payload /payload" "$work/ext4.raw" > "$work/write.log" 2>&1
truncate -s 96M "$work/ext4.raw"
geometry() { dumpe2fs -h "$work/ext4.raw" 2>/dev/null | awk -F: '/^Block count:/{blocks=$2+0} /^Block size:/{size=$2+0} END{print blocks,size}'; }
read -r blocks size < <(geometry)
reject public_ext4_full_capacity 100663296 "$blocks" "$size"
e2fsck -f -p "$work/ext4.raw" > "$work/fsck.log" 2>&1
resize2fs "$work/ext4.raw" > "$work/resize.log" 2>&1
read -r blocks size < <(geometry)
public_ext4_full_capacity 100663296 "$blocks" "$size"
resize2fs "$work/ext4.raw" >> "$work/resize.log" 2>&1
read -r blocks size < <(geometry)
public_ext4_full_capacity 100663296 "$blocks" "$size" > /dev/null
debugfs -R 'cat /payload' "$work/ext4.raw" > "$work/readback" 2>/dev/null
cmp "$work/payload" "$work/readback"
[[ $(e2label "$work/ext4.raw") == UKE_LINUX ]]
public_fastboot_verify_root "$work/ext4.raw" "$uuid"
# A second root entry must fail even with the correct on-disk UUID and one matching line.
cp "$fstab" "$work/two-roots"
printf 'PARTLABEL=linux / ext4 defaults 0 0\n' >> "$work/two-roots"
reject public_root_fstab_entry "$work/two-roots"
# Check the actual composition routine without touching the host's systemd tree.
mkdir -p "$work/root/usr/bin" "$work/root/usr/libexec/senemos-uke" "$work/root/usr/lib/systemd/system" "$work/bin"
for tool in usr/bin/clear usr/bin/uke-control usr/libexec/senemos-uke/uke-install-profile usr/lib/systemd/systemd-growfs; do
    printf '#!/bin/sh\nexit 0\n' > "$work/root/$tool"; chmod +x "$work/root/$tool"
done
: > "$work/root/usr/lib/systemd/system/systemd-growfs-root.service"
mkdir -p "$work/root/var/lib/senemos/installation"
printf 'stale\n' > "$work/root/var/lib/senemos/installation/online-grow-complete"
systemctl() {
    case $* in
        *' mask '*) ln -s /dev/null "$work/root/etc/systemd/system/uke-root-grow.service";;
        *' is-enabled '*) echo enabled;;
        *) :;;
    esac
}
systemd-analyze() { :; }
public_first_boot_policy "$work/root" "$work/policy.json"
[[ ! -e $work/root/var/lib/senemos/installation/online-grow-complete && $(< "$work/root/var/lib/uke-control/swap-policy") == half ]]
grep -Fq 'Requires=systemd-growfs-root.service' "$work/root/etc/systemd/system/uke-root-capacity.service"
grep -Fq 'After=uke-root-capacity.service uke-swap-ready.service' "$work/root/etc/systemd/system/plasma-setup.service.d/20-storage-ready.conf"
grep -Fq 'After=uke-root-capacity.service uke-swap-ready.service' "$work/root/etc/systemd/system/gdm.service.d/20-storage-ready.conf"
for unit in cutefish-dm.service uke-cutefish-firstboot.service; do
    grep -Fq 'Requires=uke-root-capacity.service uke-swap-ready.service' "$work/root/etc/systemd/system/$unit.d/20-storage-ready.conf"
    grep -Fq 'After=uke-root-capacity.service uke-swap-ready.service' "$work/root/etc/systemd/system/$unit.d/20-storage-ready.conf"
done
grep -Fq 'ExecStart=/usr/bin/uke-control swap apply' "$work/root/etc/systemd/system/uke-swap-ready.service"
grep -Fq '%%s' "$work/root/etc/systemd/system/uke-root-capacity.service"
jq -e '.duplicate_grow_service_masked and .capacity_gate_before_setup and .swap_after_capacity' "$work/policy.json" >/dev/null
jq -e '.root_capacity_backend == "compatibility-shell"' "$work/policy.json" >/dev/null
mkdir -p "$work/root/usr/libexec/uke-control"
printf '#!/bin/sh\nexit 0\n' > "$work/root/usr/libexec/uke-control/ukectl"
chmod +x "$work/root/usr/libexec/uke-control/ukectl"
rpm() {
    [[ $* == *'--whatprovides uke-control(root-capacity-guard-v1)'* ]] || return 1
    printf '%s\n' uke-control
}
public_first_boot_policy "$work/root" "$work/native-policy.json"
grep -Fxq 'ExecStart=/usr/libexec/uke-control/ukectl verify-root-capacity' "$work/root/etc/systemd/system/uke-root-capacity.service"
grep -Fxq 'StandardOutput=journal' "$work/root/etc/systemd/system/uke-root-capacity.service"
public_first_boot_policy "$work/root" "$work/portable-policy.json" "UUID=$uuid"
jq -e --arg source "UUID=$uuid" '.root_selector==$source and .root_capacity_backend=="compatibility-shell"' "$work/portable-policy.json" >/dev/null
rpm() {
    [[ $* == *'--whatprovides uke-control(root-capacity-guard-v2)'* ]] || return 1
    printf '%s\n' uke-control
}
public_first_boot_policy "$work/root" "$work/portable-native-policy.json" "UUID=$uuid"
jq -e '.root_capacity_backend=="ukectl"' "$work/portable-native-policy.json" >/dev/null
grep -Fxq 'Requires=systemd-growfs-root.service' "$work/root/etc/systemd/system/uke-root-capacity.service"
jq -e '.root_capacity_backend == "ukectl" and .capacity_gate_before_setup and .swap_after_capacity' "$work/native-policy.json" >/dev/null
echo 'Private EXT4 grows to device-sized capacity, preserves its label/data and repeats safely; stale markers, undersized filesystems and unsafe geometry reject.'

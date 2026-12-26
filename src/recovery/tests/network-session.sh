#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Diskless Fedora host integration. Keep connections, DNS, DNF and RPM state private.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
rustc --edition=2021 -D warnings network-session.rs -o "$work/fixture"
mkdir "$work/root"
for mode in 0 1;do
  REGULAR=$mode timeout 30s unshare --map-auto --map-root-user --mount --pid --fork --net --mount-proc --ipc --uts \
    bash -se -- "$work/root" "$work/fixture" <<'GUEST'
set -eu
test $$ = 1
mount -t tmpfs tmpfs "$1" -o size=64m
cd "$1"
mkdir -p {dev,sys,proc,system/{dev,proc,sys,tmp,run,boot,efi,persist,firmware,vendor,usr/{lib,lib64,bin,share},etc/NetworkManager/system-connections,var/lib/NetworkManager}}
mount -t sysfs -o ro sysfs sys
for x in null zero full tty random urandom;do touch dev/$x; mount --bind /dev/$x dev/$x; done
mount --bind /proc proc
cd system
# Match Fedora root traversal. The dbus user needs /proc/self/fdinfo for PID checks.
chmod 0755 .
for x in lib64 bin;do ln -s usr/$x $x; done
if [ "${REGULAR:-0}" = 1 ]; then printf fixture > etc/resolv.conf; else ln -s ../run/systemd/resolve/stub-resolv.conf etc/resolv.conf; fi
for x in passwd group nsswitch.conf machine-id;do cp -L /etc/$x etc/;done
for x in usr/lib64 usr/share;do mount --bind /$x $x;mount -o remount,bind,ro $x;done
for x in NetworkManager dnf5 dbus-daemon nmcli wpa_supplicant busctl sleep;do cp /usr/bin/$x usr/bin/;done
mkdir -p usr/lib/sysimage/rpm var/cache/libdnf5 var/log root etc/dnf etc/yum.repos.d
mkdir -p usr/lib/rpm
mount --bind /usr/lib/rpm usr/lib/rpm
mount -o remount,bind,ro usr/lib/rpm
exec "$2" "$1"
GUEST
done

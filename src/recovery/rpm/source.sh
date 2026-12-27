#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Use the verified Fedora recoveryctl 1.0.0 source archive from build 11431081.
set -euo pipefail
umask 022
here=$(dirname "$(realpath "$0")")
parent=$(realpath -e "$1")
out=$(realpath -m "$2")
test ! -e "$out"
echo "3a7633f186ab68b80ff6df0ba9c64c9f5ac43178af5c6627dcd0f799c1e2cf57  $parent" | sha256sum -c -
export SOURCE_DATE_EPOCH=1797897600 LC_ALL=C TZ=UTC
mkdir -p "$out"/{SPECS,SOURCES,SRPMS}
tmp=$(mktemp -d "$out/tmp.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
name=uke-recoveryctl-3.22.1
src=$tmp/$name
mkdir -p "$src/linux-recovery"
tar --strip-components=1 -xf "$parent" -C "$src"
(cd "$src";sha256sum --quiet -c SOURCE-FILES.sha256)
sed -i 's/1\.0\.0/3.22.1/' "$src/src/device/xiaomi/uke/recoveryctl/release.hpp"
patch --fuzz=0 -d "$src/src/device/xiaomi/uke/recoveryctl" -p1 < "$here/cli.patch"
install -m0644 "$here/.."/{uke-recovery-info,*.rs,ui.cpp,*.hpp,grafit_*_test.cpp,global-304.sha256,emergency-adsp.sha256,uke-recovery-firmware.service,uke-recovery-sync.service,uke-recovery-sync.timer,build.sh,runtime.sh,guest-runtime.sh,initramfs.sh,test-hash} "$here/../../../LICENSE" "$src/linux-recovery/"
install -m0644 "$here/../COMMANDS.md" "$here/../RESCUE.md" "$here/../SHELL.md" "$here/../DIAGNOSTICS.md" "$here/../FILETOOLS.md" "$here/../DISKS.md" "$here/../RAW.md" "$here/../MEMORY.md" "$src/linux-recovery/"
cp -a "$here/../po" "$src/linux-recovery/"
install -d "$src/linux-recovery/artwork"
install -m0644 "$here/../artwork/"{*.svg,pack.cpp} "$src/linux-recovery/artwork/"
(cd "$src";find . -type f ! -name SOURCE-FILES.sha256 -print0 |sort -z |xargs -0 sha256sum > "$tmp/manifest"
 mv "$tmp/manifest" SOURCE-FILES.sha256)
tar -C "$tmp" --mode='u+rwX,go+rX,go-w' --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner -cf - "$name" |xz -T1 >"$out/SOURCES/$name.tar.xz"
install -m0644 "$here/uke-recoveryctl.spec" "$out/SPECS/"
(cd "$out";rpmbuild -bs --target aarch64 --define '_topdir .' --define '_buildhost reproducible' --define 'use_source_date_epoch_as_buildtime 1' SPECS/uke-recoveryctl.spec)

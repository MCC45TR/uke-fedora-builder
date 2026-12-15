#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Exercise the image composer only. No passwords, disks or host units.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck disable=SC1091
source "$here/src/public/first-encryption.sh"
base=$(mktemp -d)
trap 'rm -rf -- "$base"' EXIT
root=$base/root
release=7.3.8-38-unstable
rpm() { [[ $* == "--root $root -q --whatprovides uke-control(hwkm-root-v1)" ]]; }
expect_refusal() {
    if public_first_encryption "$root" kde dev ext4 "$release" 2>/dev/null; then exit 1; fi
    [[ ! -e $root/etc/uke-first-encryption ]]
}
mkdir -p "$root/etc"
echo 'UID_MIN 1000' >"$root/etc/login.defs"
echo 'plasma-setup:x:951:951::/run/plasma-setup:/sbin/nologin' >"$root/etc/passwd"
for path in usr/libexec/senemos-uke/"$release"/{root-setup,root-convert,root-shutdown,root-policy,uke-hwkm-luks} \
    usr/libexec/uke-control-qt/root-encryption usr/lib/pam.d/uke-root-encryption \
    usr/lib64/qt6/qml/org/uke/FirstSetup/{qmldir,libuke_first_setup.so} \
    usr/lib/systemd/system/uke-first-encryption{.socket,@.service} \
    usr/share/plasma/packages/org.kde.plasmasetup.{account,finished}/metadata.json; do
    install -Dm755 /usr/bin/true "$root/$path"
done
public_first_encryption "$root" gnome dev ext4 "$release"
public_first_encryption "$root" kde stable ext4 "$release"
public_first_encryption "$root" kde dev btrfs "$release"
test ! -e "$root/etc/uke-first-encryption"
touch "$root/etc/plasma-setup-done"
expect_refusal
unlink "$root/etc/plasma-setup-done"
echo 'owner:x:1000:1000::/home/owner:/bin/bash' >>"$root/etc/passwd"
expect_refusal
sed -i '/^owner:/d' "$root/etc/passwd"
mv "$root/usr/libexec" "$root/hold"
expect_refusal
mv "$root/hold" "$root/usr/libexec"
ln -s "$base" "$root/etc/systemd"
expect_refusal
unlink "$root/etc/systemd"
public_first_encryption "$root" kde dev ext4 "$release"
test -f "$root/etc/uke-first-encryption"
test -L "$root/etc/systemd/system/plasma-setup.service.wants/uke-first-encryption.socket"
dest=$root/usr/share/plasma/packages/org.uke.plasmasetup.encryption
jq -e '.KPackageStructure=="KDE/PlasmaSetup" and ."X-KDE-Weight">20 and ."X-KDE-Weight"<200' "$dest/metadata.json" >/dev/null
cmp "$dest/contents/ui/main.qml" "$here/src/public/plasma-encryption/contents/ui/main.qml"
echo 'First setup image eligibility and refusal tests passed'

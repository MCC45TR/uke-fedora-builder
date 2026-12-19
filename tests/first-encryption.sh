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
package=usr/share/plasma/packages/org.uke.plasmasetup.encryption
rpm() {
    if [[ $* == "--root $root -qf --qf %{NAME} /$package/"* ]]; then
        printf '%s' "${page_owner:-uke-control-gui-qt}"
        return
    fi
    [[ $* == "--root $root -q --whatprovides uke-control(hwkm-root-v1)" ||
       $* == "--root $root -q cryptsetup device-mapper dracut uke-control-gui-gtk" ||
       $* == "--root $root -q cryptsetup device-mapper dracut uke-control-gui-qt" ]]
}
expect_refusal() {
    if public_first_encryption "$root" kde dev ext4 "$release" 2>/dev/null; then exit 1; fi
    [[ ! -e $root/etc/uke-first-encryption ]]
}
mkdir -p "$root/etc"
echo 'UID_MIN 1000' >"$root/etc/login.defs"
echo 'plasma-setup:x:951:951::/run/plasma-setup:/sbin/nologin' >"$root/etc/passwd"
for path in usr/libexec/senemos-uke/"$release"/{root-setup,root-convert,root-shutdown,root-policy,uke-hwkm-luks} \
    usr/bin/uke-control usr/bin/pkexec usr/bin/cryptsetup usr/bin/dmsetup usr/lib/dracut/dracut-install; do
    install -Dm755 /usr/bin/true "$root/$path"
done
ln -s uke-control "$root/usr/bin/ukectl"
gtk=(usr/bin/uke-control-gtk usr/share/applications/org.uke.Control.Gtk.desktop
     usr/share/polkit-1/actions/org.senemos.uke.gtk-root-encryption.policy
     usr/libexec/uke-control-gtk/root-encryption usr/lib/pam.d/uke-gtk-root-encryption)
for path in "${gtk[@]}"; do
    if public_first_encryption "$root" gnome dev ext4 "$release" 2>/dev/null; then exit 1; fi
    install -Dm755 /usr/bin/true "$root/$path"
done
public_first_encryption "$root" gnome dev ext4 "$release"
expect_refusal
install -Dm755 /usr/bin/true "$root/usr/bin/uke-control-qt"
if public_first_encryption "$root" gnome dev ext4 "$release" 2>/dev/null; then exit 1; fi
rm "$root/usr/bin/uke-control-qt"
test ! -e "$root/etc/uke-first-encryption"
test ! -e "$root/etc/systemd"
chmod a-x "$root/usr/libexec/senemos-uke/$release/root-setup"
if public_first_encryption "$root" gnome dev ext4 "$release" 2>/dev/null; then exit 1; fi
chmod a+x "$root/usr/libexec/senemos-uke/$release/root-setup"
for path in "${gtk[@]}"; do rm "$root/$path"; done
for path in usr/bin/uke-control-qt usr/share/applications/org.uke.ControlQt.desktop \
    usr/share/polkit-1/actions/org.senemos.uke.root-encryption.policy \
    usr/libexec/uke-control-qt/{root-encryption,first-setup-ready} usr/lib/pam.d/uke-root-encryption \
    usr/lib64/qt6/qml/org/uke/FirstSetup/{qmldir,libuke_first_setup.so} \
    usr/lib/systemd/system/uke-first-encryption{.socket,@.service} \
    usr/share/plasma/packages/org.kde.plasmasetup.{account,finished}/metadata.json; do
    install -Dm755 /usr/bin/true "$root/$path"
done
expect_refusal
install -Dm644 /dev/null "$root/$package/metadata.json"
printf '%s\n' '{"KPackageStructure":"KDE/PlasmaSetup","X-KDE-Weight":190}' >"$root/$package/metadata.json"
install -Dm644 /usr/bin/true "$root/$package/contents/ui/main.qml"
page_owner=another-package expect_refusal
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
if public_first_encryption "$root" gnome dev ext4 "$release"; then exit 1; fi
test -L "$root/etc/systemd/system/plasma-setup.service.wants/uke-first-encryption.socket"
dest=$root/usr/share/plasma/packages/org.uke.plasmasetup.encryption
jq -e '.KPackageStructure=="KDE/PlasmaSetup" and ."X-KDE-Weight">20 and ."X-KDE-Weight"<200' "$dest/metadata.json" >/dev/null
cmp "$dest/contents/ui/main.qml" /usr/bin/true
test -x "$root/usr/libexec/uke-control-qt/first-setup-ready"
test ! -e "$root/etc/systemd/system/uke-first-encryption@.service.d/10-setup.conf"
echo 'First setup uses the Qt RPM page and opts in only on supported fresh roots'

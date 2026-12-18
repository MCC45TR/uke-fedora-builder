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
rpm() {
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
    usr/libexec/uke-control-qt/root-encryption usr/lib/pam.d/uke-root-encryption \
    usr/lib64/qt6/qml/org/uke/FirstSetup/{qmldir,libuke_first_setup.so} \
    usr/lib/systemd/system/uke-first-encryption{.socket,@.service} \
    usr/share/plasma/packages/org.kde.plasmasetup.{account,finished}/metadata.json; do
    install -Dm755 /usr/bin/true "$root/$path"
done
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
cmp "$dest/contents/ui/main.qml" "$here/src/public/plasma-encryption/contents/ui/main.qml"
guard=$root/usr/libexec/uke-control-qt/first-setup-ready
test -x "$guard"
cmp "$guard" "$here/src/public/plasma-encryption/check-ready"
grep -Fxq 'ExecCondition=/usr/libexec/uke-control-qt/first-setup-ready' \
    "$root/etc/systemd/system/uke-first-encryption@.service.d/10-setup.conf"
grep -Fxq 'StandardError=journal' \
    "$root/etc/systemd/system/uke-first-encryption@.service.d/10-setup.conf"

# Run the real status and version checks against an isolated setup fixture.
sed -e 's|/dev/uke-hwkm-luks|/dev/null|g' \
    -e 's|/sys/class/power_supply/qcom-battmgr-usb/online|$base/online|g' \
    -e 's|/sys/class/power_supply/qcom-battmgr-bat/capacity|$base/capacity|g' \
    -e 's|/usr/libexec/senemos-uke/|$root/usr/libexec/senemos-uke/|g' \
    -e 's|/etc/plasma-setup-done|$root/etc/plasma-setup-done|g' \
    -e 's|/dev/mapper/uke-root|$root/already-open|g' "$guard" > "$base/guard"
export base root release
ukectl() { [[ $* == 'update status --json' ]] && cat "$base/state"; }
findmnt() { echo ext4; }
uname() { echo "$release"; }
export -f ukectl findmnt uname
echo 1 > "$base/online"
echo 80 > "$base/capacity"
jq -n --arg v "$release" '{complete:true,issues:[],pending_slot_switch:false,
   running_kernel:$v,current_slot:"b",next_boot_slot:"b",
   kernel_approval:{running_kernel_approved:true,accepted_kernel_verified:true,accepted_slot:"b",accepted_kernel:$v},
   slots:[{slot:"a",bootable:true,kernel_release:$v},{slot:"b",bootable:true,kernel_release:$v}]}' >"$base/good"
cp "$base/good" "$base/state"
bash "$base/guard"
jq '.slots[1].kernel_release=null' "$base/good" >"$base/state"
if bash "$base/guard" 2>"$base/refusal"; then exit 1; fi
grep -Fq 'both slots need compatible Uke kernels' "$base/refusal"
for change in '.slots[0].kernel_release="7.3.8-36-unstable"' '.slots[0].bootable=false' \
              '.pending_slot_switch=true' '.kernel_approval.accepted_kernel_verified=false' \
              '.slots[1].slot="a"' '.issues=["error"]'; do
    jq "$change" "$base/good" >"$base/state"
    if bash "$base/guard"; then exit 1; fi
done
cp "$base/good" "$base/state"
for capacity in 79 101 '80+1'; do
    echo "$capacity" > "$base/capacity"
    if bash "$base/guard"; then exit 1; fi
done
echo 80 > "$base/capacity"
echo 0 > "$base/online"
if bash "$base/guard"; then exit 1; fi
echo 'First setup image, slot compatibility, power and refusal tests passed'

#!/usr/bin/env bash
# Cross-desktop package contamination is rejected; shared Qt/KDE libraries pass.
set -Eeuo pipefail
builder=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=../src/public/desktop-isolation.sh
# shellcheck disable=SC1091
source "$builder/src/public/desktop-isolation.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
packages() { printf '%s-0:1-1.fc46.aarch64\n' "$@" | sort; }
for desktop in kde plasma-mobile gnome cutefish nextkde; do
    case $desktop in
        kde) packages plasma-workspace plasma-setup libplasma > "$work/$desktop";;
        plasma-mobile) packages plasma-workspace plasma-login-manager plasma-mobile plasma-settings plasma-keyboard plasma-lookandfeel-fedora-mobile > "$work/$desktop";;
        gnome) packages gnome-shell gdm gnome-initial-setup libplasma plasma-workspace-common > "$work/$desktop";;
        cutefish) mapfile -t selected < <(jq -r '.required_packages[]' "$builder/configs/images/cutefish-rawhide.json"); packages "${selected[@]}" gnome-keyring qt6-qtbase > "$work/$desktop";;
        nextkde) packages plasma-workspace plasma-setup nextkde quickshell > "$work/$desktop";;
    esac
    packages uke-control >> "$work/$desktop"
    if [[ $desktop == cutefish ]]; then
        public_desktop_isolation "$work/$desktop" "$desktop" dev
        continue
    fi
    if [[ $desktop == gnome ]]; then native=gtk other=qt; else native=qt other=gtk; fi
    for channel in stable dev; do
        if public_desktop_isolation "$work/$desktop" "$desktop" "$channel" >/dev/null 2>&1; then exit 1; fi
        { cat "$work/$desktop"; packages "uke-control-gui-$native"; } > "$work/selected"
        public_desktop_isolation "$work/selected" "$desktop" "$channel"
        for leak in "uke-control-gui-$other" "uke-control-$other"; do
            { cat "$work/selected"; packages "$leak"; } > "$work/mixed"
            if public_desktop_isolation "$work/mixed" "$desktop" "$channel" >/dev/null 2>&1; then exit 1; fi
        done
    done
    mv "$work/selected" "$work/$desktop"
done
packages plasma-setup >> "$work/plasma-mobile"
if public_desktop_isolation "$work/plasma-mobile" plasma-mobile >/dev/null 2>&1;then exit 1;fi
packages plasma-workspace >> "$work/gnome"
if public_desktop_isolation "$work/gnome" gnome > /dev/null 2>&1; then exit 1; fi
packages gnome-shell >> "$work/kde"
if public_desktop_isolation "$work/kde" kde > /dev/null 2>&1; then exit 1; fi
for leak in uke-control-gui-qt uke-control-gui-gtk gdm gnome-shell gnome-session-wayland-session plasma-workspace plasma-workspace-common kf6-kconfig kio-core libplasma sddm xdg-desktop-portal-gnome; do
    cp "$work/cutefish" "$work/leak"
    packages "$leak" >> "$work/leak"
    if public_desktop_isolation "$work/leak" cutefish >/dev/null 2>&1; then exit 1; fi
done
echo 'GNOME cannot inherit Plasma, KDE cannot inherit GNOME, and every selected session is required; Cutefish rejects every foreign desktop dependency.'

# Exercise the archive guard on a serialized filesystem, without a loop device.
root=$work/mobile
dir=$root/etc/uke-mobile-enrollment
units=$root/etc/systemd/system
helper=$builder/src/public/mobile-account.sh
mkdir -p "$units/multi-user.target.wants" "$root/usr/libexec"
install -d -m0700 "$dir"
printf 'uke-mobile-v1\n' >"$dir/pending"
chmod 0600 "$dir/pending"
install -m0755 "$helper" "$root/usr/libexec/uke-mobile-account"
sed -n '/^\[Unit\]$/,/^UNIT$/ { /^UNIT$/!p; }' "$builder/src/public/desktop-setup.sh" >"$units/uke-mobile-account.service"
ln -s ../uke-mobile-account.service "$units/multi-user.target.wants/"
mkfs.ext4 -q -d "$root" -F "$work/fresh.ext4" 16M
public_mobile_readback "$work/fresh.ext4" "$helper"
debugfs -w -R 'write /dev/null /etc/uke-mobile-enrollment/request' "$work/fresh.ext4" >/dev/null 2>&1
if public_mobile_readback "$work/fresh.ext4" "$helper";then exit 1;fi
debugfs -w -R 'rm /etc/uke-mobile-enrollment/request' "$work/fresh.ext4" >/dev/null 2>&1
public_mobile_readback "$work/fresh.ext4" "$helper"
debugfs -w -R 'write /dev/null /usr/libexec/plasma-setup' "$work/fresh.ext4" >/dev/null 2>&1
if public_mobile_readback "$work/fresh.ext4" "$helper";then exit 1;fi
echo 'PASS Mobile profile serialized account and desktop isolation'

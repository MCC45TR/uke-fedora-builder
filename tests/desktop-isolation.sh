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
        plasma-mobile) packages plasma-workspace plasma-setup plasma-mobile plasma-settings plasma-keyboard plasma-lookandfeel-fedora-mobile > "$work/$desktop";;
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
        if [[ $desktop == gnome && $channel == dev ]]; then
            if public_desktop_isolation "$work/selected" "$desktop" dev >/dev/null 2>&1; then exit 1; fi
            packages uke-gnome-keyboard-rs hunspell-tr >> "$work/selected"
            { cat "$work/selected"; packages uke-plasma-keyboard-rs; } > "$work/leak"
            if public_desktop_isolation "$work/leak" "$desktop" dev >/dev/null 2>&1; then exit 1; fi
        fi
        if [[ $desktop == kde && $channel == dev ]]; then
            if public_desktop_isolation "$work/selected" "$desktop" "$channel" >/dev/null 2>&1; then exit 1; fi
            packages uke-kstage >> "$work/selected"
        else
            { cat "$work/selected"; packages uke-kstage; } > "$work/leak"
            if public_desktop_isolation "$work/leak" "$desktop" "$channel" >/dev/null 2>&1; then exit 1; fi
        fi
        public_desktop_isolation "$work/selected" "$desktop" "$channel"
        if [[ $channel == dev && $native == qt ]]; then
            optional_apps=(
                google-chrome-stable solidcraft brave-browser firefox blender
                rawtherapee xournalpp krita audacity shotcut kdenlive obs-studio vlc
                libreoffice-writer libreoffice-calc libreoffice-impress darktable digikam
                scribus godot thunderbird filezilla keepassxc qbittorrent transmission-gtk
                remmina musescore stellarium marble prusa-slicer
            )
            for app in "${optional_apps[@]}"; do
                { cat "$work/selected"; packages "$app"; } > "$work/bundled-app"
                if public_desktop_isolation "$work/bundled-app" "$desktop" "$channel" >/dev/null 2>&1; then exit 1; fi
            done
        fi
        for leak in "uke-control-gui-$other" "uke-control-$other"; do
            { cat "$work/selected"; packages "$leak"; } > "$work/mixed"
            if public_desktop_isolation "$work/mixed" "$desktop" "$channel" >/dev/null 2>&1; then exit 1; fi
        done
    done
    mv "$work/selected" "$work/$desktop"
done
packages plasma-workspace >> "$work/gnome"
if public_desktop_isolation "$work/gnome" gnome > /dev/null 2>&1; then exit 1; fi
packages gnome-shell >> "$work/kde"
if public_desktop_isolation "$work/kde" kde > /dev/null 2>&1; then exit 1; fi
for leak in uke-control-gui-qt uke-control-gui-gtk gdm gnome-shell gnome-session-wayland-session plasma-workspace plasma-workspace-common kf6-kconfig kio-core libplasma sddm xdg-desktop-portal-gnome; do
    cp "$work/cutefish" "$work/leak"
    packages "$leak" >> "$work/leak"
    if public_desktop_isolation "$work/leak" cutefish >/dev/null 2>&1; then exit 1; fi
done
echo 'Desktop isolation and on-demand Plasma Setup applications verified.'

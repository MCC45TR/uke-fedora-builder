#!/usr/bin/bash
# Verify the offline profile with the distribution's tmpfiles implementation.
set -Eeuo pipefail
builder=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=../src/public/desktop-setup.sh
# shellcheck disable=SC1091
source "$builder/src/public/desktop-setup.sh"
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT

fixture() {
    local root=$1
    mkdir -p "$root"/{etc,run,usr/bin,usr/lib/tmpfiles.d,usr/share/applications}
    printf 'plasma-setup:x:%s:%s:Plasma Setup:/run/plasma-setup:/bin/sh\n' "$(id -u)" "$(id -g)" > "$root/etc/passwd"
    printf 'plasma-setup:x:%s:\n' "$(id -g)" > "$root/etc/group"
    printf 'd /run/plasma-setup 0750 plasma-setup plasma-setup -\n' > "$root/usr/lib/tmpfiles.d/plasma-setup-tmpfiles.conf"
    printf '[Desktop Entry]\nExec=plasma-keyboard\n' > "$root/usr/share/applications/org.kde.plasma.keyboard.desktop"
    printf '#!/bin/sh\nexit 99\n' > "$root/usr/bin/plasma-keyboard"
    chmod 755 "$root/usr/bin/plasma-keyboard"
}

refuse() {
    if public_plasma_setup_keyboard "$1" > "$work/refusal" 2>&1; then
        printf 'Unsafe first-setup keyboard root accepted\n' >&2
        return 1
    fi
}

root=$work/fresh
fixture "$root"
public_plasma_setup_keyboard "$root"
profile=$root/etc/tmpfiles.d/uke-plasma-setup-keyboard.conf
inode=$(stat -c %i "$profile")
public_plasma_setup_keyboard "$root"
[[ $(stat -c %i "$profile") == "$inode" ]]
systemd-tmpfiles --root="$root" --create --prefix=/run/plasma-setup
config=$root/run/plasma-setup/.config/kwinrc
printf '[Wayland]\nInputMethod=/usr/share/applications/org.kde.plasma.keyboard.desktop\nVirtualKeyboardMode=2\n' | cmp - "$config"
[[ $(stat -c %a "$config") == 600 && ! -e $root/etc/xdg/kwinrc ]]
printf '[Wayland]\nVirtualKeyboardMode=0\n' > "$config"
systemd-tmpfiles --root="$root" --create --prefix=/run/plasma-setup
printf '[Wayland]\nVirtualKeyboardMode=0\n' | cmp - "$config"

touch "$root/etc/plasma-setup-done"
refuse "$root"
[[ $(stat -c %i "$profile") == "$inode" ]]
fixture "$work/linked"
ln -s "$root/etc/tmpfiles.d" "$work/linked/etc/tmpfiles.d"
refuse "$work/linked"
fixture "$work/missing"
rm "$work/missing/usr/bin/plasma-keyboard"
refuse "$work/missing"
grep -Fq 'Plasma Keyboard is missing' "$work/refusal"
[[ ! -e $work/missing/etc/tmpfiles.d ]]
refuse /
printf 'First-setup keyboard is scoped to the volatile setup home and preserves existing settings.\n'

root=$work/dev
fixture "$root"
if public_plasma_setup_keyboard "$root" dev; then exit 1; fi
cp "$root/usr/bin/plasma-keyboard" "$root/usr/bin/uke-plasma-keyboard-rs"
touch "$root/usr/share/applications/org.uke.PlasmaKeyboardRust.desktop"
public_plasma_setup_keyboard "$root" dev
systemd-tmpfiles --root="$root" --create --prefix=/run/plasma-setup
grep -Fx 'InputMethod=/usr/share/applications/org.uke.PlasmaKeyboardRust.desktop' "$root/run/plasma-setup/.config/kwinrc"


for path in /usr/share/plasma/packages/org.uke.plasmasetup.apps/{metadata.json,contents/ui/main.qml} \
            /usr/libexec/uke-control-qt/first-setup-apps \
            /usr/share/uke-control-qt/first-setup/{geometry.conf,kwinrulesrc} \
            /usr/lib/systemd/system/uke-first-apps{.socket,@.service} \
            /usr/lib/systemd/system/plasma-setup.service.d/30-uke-setup-geometry.conf; do
    install -Dm755 /usr/bin/true "$root$path"
done
mkdir -p "$root/usr/lib/systemd/system/plasma-setup.service.wants"
ln -s ../uke-first-apps.socket "$root/usr/lib/systemd/system/plasma-setup.service.wants/uke-first-apps.socket"
rpm() {
    if [[ $* == "--root $root -q plasma-discover uke-control-gui-qt" ]]; then
        return 0
    fi
    [[ $* == "--root $root -qf --qf %{NAME} /usr/"* ]] &&
        printf '%s' "${owner:-uke-control-gui-qt}"
}
public_plasma_setup_apps "$root"
if owner=unrelated public_plasma_setup_apps "$root"; then exit 1; fi
unlink "$root/usr/lib/systemd/system/plasma-setup.service.wants/uke-first-apps.socket"
if public_plasma_setup_apps "$root"; then exit 1; fi
echo 'Packaged application page, setup-only geometry and socket checks passed'

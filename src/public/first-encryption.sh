#!/usr/bin/env bash
# Install only on a newly composed, compatible first-run root.
public_first_encryption() {
    local root=$1 desktop=$2 channel=$3 fs=$4 release=$5 path dest wants
    case $desktop in kde|plasma-mobile|nextkde|gnome) ;; *) return 0 ;; esac
    [[ ( $channel == dev || ( $channel == stable && $release == 7.3.9-72-unstable ) ) && $fs == ext4 ]] || return 0
    [[ $release =~ ^[0-9]+[.][0-9]+[.][0-9]+-[0-9]+-unstable$ ]] || return 1
    [[ -d $root && ! -L $root && $(realpath -e "$root") != / ]] || return 1
    # Check the native frontend separately from the shared kernel tools.
    local frontend=qt pam=uke-root-encryption policy=org.senemos.uke.root-encryption app=org.uke.ControlQt
    if [[ $desktop == gnome ]]; then
        frontend=gtk
        pam=uke-gtk-root-encryption
        policy=org.senemos.uke.gtk-root-encryption
        app=org.uke.Control.Gtk
    fi
    [[ $(readlink "$root/usr/bin/ukectl") == uke-control ]] || return 1
    for path in usr/bin/uke-control-"$frontend" usr/bin/uke-control usr/bin/pkexec usr/bin/cryptsetup usr/bin/dmsetup \
                usr/lib/dracut/dracut-install \
                usr/libexec/senemos-uke/"$release"/{root-setup,root-convert,root-shutdown,root-policy,uke-hwkm-luks} \
                usr/libexec/uke-control-"$frontend"/root-encryption; do
        [[ -f $root/$path && -x $root/$path && ! -L $root/$path ]] ||
            { echo "Missing encryption executable $path" >&2; return 1; }
    done
    for path in usr/lib/pam.d/"$pam" usr/share/applications/"$app".desktop \
                usr/share/polkit-1/actions/"$policy".policy; do
        [[ -s $root/$path && ! -L $root/$path ]] || { echo "Missing encryption input $path" >&2; return 1; }
    done
    rpm --root "$root" -q --whatprovides 'uke-control(hwkm-root-v1)' >/dev/null || return 1
    rpm --root "$root" -q cryptsetup device-mapper dracut "uke-control-gui-$frontend" >/dev/null || return 1
    if [[ $desktop == gnome ]]; then
        for path in usr/bin/uke-control-qt usr/share/applications/org.uke.ControlQt.desktop \
                    etc/uke-first-encryption etc/systemd/system/plasma-setup.service.wants/uke-first-encryption.socket; do
            [[ ! -e $root/$path && ! -L $root/$path ]] || return 1
        done
        return 0
    fi
    # A provisioned test account skips the setup wizard. Keep the Qt storage tools.
    if [[ $desktop == plasma-mobile && -n ${UKE_MOBILE_TEST_HASH:-} ]]; then return 0; fi
    for path in etc etc/systemd etc/systemd/system etc/systemd/system/plasma-setup.service.wants \
                usr usr/share usr/share/plasma usr/share/plasma/packages; do
        [[ ! -L $root/$path && ( ! -e $root/$path || -d $root/$path ) ]] || return 1
    done
    for path in etc/plasma-setup-done etc/uke-first-encryption run/uke-hwkm-active; do
        [[ ! -e $root/$path && ! -L $root/$path ]] || return 1
    done
    [[ $(awk '$1=="UID_MIN" {print $2}' "$root/etc/login.defs") == 1000 ]] || return 1
    awk -F: '$3>=1000 && $3<=60000 {exit 1} $1=="plasma-setup" && $3>0 && $3<1000 {found=1}
             END {if (!found) exit 1}' "$root/etc/passwd" || return 1
    dest=$root/usr/share/plasma/packages/org.uke.plasmasetup.encryption
    [[ -d $dest && ! -L $dest && ! -L $dest/contents && ! -L $dest/contents/ui ]] || return 1
    for path in usr/share/plasma/packages/org.uke.plasmasetup.encryption/{metadata.json,contents/ui/main.qml} \
                usr/lib64/qt6/qml/org/uke/FirstSetup/{qmldir,libuke_first_setup.so} \
                usr/libexec/uke-control-qt/first-setup-ready \
                usr/lib/systemd/system/uke-first-encryption{.socket,@.service} \
                usr/share/plasma/packages/org.kde.plasmasetup.{account,finished}/metadata.json; do
        [[ -s $root/$path && ! -L $root/$path ]] || { echo "Missing enrollment input $path" >&2; return 1; }
    done
    for path in "${dest#"$root"}"/{metadata.json,contents/ui/main.qml}; do
        [[ $(rpm --root "$root" -qf --qf '%{NAME}' "$path") == uke-control-gui-qt ]] || return 1
    done
    wants=$root/etc/systemd/system/plasma-setup.service.wants
    install -d -m755 "$wants" || return
    ln -s /usr/lib/systemd/system/uke-first-encryption.socket "$wants/uke-first-encryption.socket" || return
    install -m644 /dev/null "$root/etc/uke-first-encryption"
}

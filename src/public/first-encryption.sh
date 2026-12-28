#!/usr/bin/env bash
# Tagged slot names need the matching updater, firmware helper and Qt guard.
first_encryption_version() {
    local installed
    installed=$(rpm --root "$1" -q --qf '%{VERSION}-%{RELEASE}' "$2") || return 1
    if [[ ! $installed =~ ^[0-9]+([.][0-9]+)*-[0-9]+([.]fc[0-9]+)?$ ]] ||
        ! printf '%s\n' "$3" "$installed" | LC_ALL=C sort -V -C; then
        echo "Disk encryption requires $2 >= $3, found $installed" >&2
        return 1
    fi
}

# Install only on a newly composed, compatible first-run root.
public_first_encryption() {
    local root=$1 desktop=$2 channel=$3 fs=$4 release=$5 path dest wants
    case $desktop in kde|plasma-mobile|nextkde|gnome) ;; *) return 0 ;; esac
    [[ ( $channel == dev || ( $channel == stable && $release =~ ^7[.]3[.]9-72-(unstable|senemos)$ ) ) && $fs == ext4 ]] || return 0
    [[ $release =~ ^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-(unstable|senemos-development)$ ||
       ( $channel == stable && $release == 7.3.9-72-senemos ) ]] || return 1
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
    if [[ $release == *-senemos-development || $release == *-senemos ]]; then
        first_encryption_version "$root" uke-control 3.113.0-1 || return 1
        first_encryption_version "$root" uke-firmware-303040 3.0.304.0-34 || return 1
        if [[ $frontend == qt ]]; then
            first_encryption_version "$root" uke-control-gui-qt 1.103.1-1 || return 1
        fi
    fi
    if [[ $desktop == gnome ]]; then
        for path in usr/bin/uke-control-qt usr/share/applications/org.uke.ControlQt.desktop \
                    etc/uke-first-encryption etc/systemd/system/plasma-setup.service.wants/uke-first-encryption.socket; do
            [[ ! -e $root/$path && ! -L $root/$path ]] || return 1
        done
        return 0
    fi
    # Mobile keeps Qt storage encryption after login, without Plasma Setup.
    if [[ $desktop == plasma-mobile ]]; then
        [[ ! -e $root/etc/uke-first-encryption && ! -L $root/etc/uke-first-encryption ]] || return 1
        return 0
    fi
    for path in etc etc/systemd etc/systemd/system etc/systemd/system/plasma-setup.service.wants \
                usr usr/share usr/share/plasma usr/share/plasma/packages; do
        [[ ! -L $root/$path && ( ! -e $root/$path || -d $root/$path ) ]] || return 1
    done
    for path in etc/systemd/system/uke-first-encryption@.service.d/10-setup.conf \
                etc/plasma-setup-done etc/uke-first-encryption run/uke-hwkm-active; do
        [[ ! -e $root/$path && ! -L $root/$path ]] || return 1
    done
    [[ $(awk '$1=="UID_MIN" {print $2}' "$root/etc/login.defs") == 1000 ]] || return 1
    awk -F: '$3>=1000 && $3<=60000 {exit 1} $1=="plasma-setup" && $3>0 && $3<1000 {found=1}
             END {if (!found) exit 1}' "$root/etc/passwd" || return 1
    dest=$root/usr/share/plasma/packages/org.uke.plasmasetup.encryption
    [[ -d $dest && ! -L $dest && ! -L $dest/contents && ! -L $dest/contents/ui ]] || return 1
    for path in usr/share/plasma/packages/org.kde.plasmasetup.{account,finished}/metadata.json; do
        [[ -s $root/$path && ! -L $root/$path ]] || return 1
    done
    for path in "${dest#"$root"}"/{metadata.json,contents/ui/main.qml} \
                /usr/lib64/qt6/qml/org/uke/FirstSetup/{qmldir,libuke_first_setup.so} \
                /usr/libexec/uke-control-qt/{first-setup-ready,root-encryption} \
                /usr/lib/systemd/system/uke-first-encryption{.socket,@.service} \
                /usr/lib/pam.d/uke-root-encryption; do
        [[ -f $root$path && -s $root$path && ! -L $root$path &&
           $(rpm --root "$root" -qf --qf '%{NAME}' "$path") == uke-control-gui-qt ]] ||
            { echo "Missing or unowned Plasma disk encryption input: $path" >&2; return 1; }
    done
    [[ -x $root/usr/libexec/uke-control-qt/first-setup-ready ]] || return 1
    jq -e '.KPackageStructure=="KDE/PlasmaSetup" and .KPlugin.Id=="org.uke.plasmasetup.encryption"
        and ."X-KDE-ParentApp"=="org.kde.plasmasetup" and ."X-KDE-Weight"==190' "$dest/metadata.json" >/dev/null || return 1
    local units=$root/usr/lib/systemd/system
    grep -Fxq 'ListenSequentialPacket=/run/uke-first-encryption.sock' "$units/uke-first-encryption.socket" || return 1
    grep -Fxq 'SocketUser=plasma-setup' "$units/uke-first-encryption.socket" || return 1
    grep -Fxq 'SocketMode=0600' "$units/uke-first-encryption.socket" || return 1
    grep -Fxq 'ExecStart=/usr/libexec/uke-control-qt/root-encryption first-setup' "$units/uke-first-encryption@.service" || return 1
    wants=$root/etc/systemd/system/plasma-setup.service.wants
    install -d -m755 "$wants" || return
    ln -sT /usr/lib/systemd/system/uke-first-encryption.socket "$wants/uke-first-encryption.socket" || return
    install -m644 /dev/null "$root/etc/uke-first-encryption"
}

# Read-only verification of the serialized ext4 image. debugfs can return
# success even when a lookup fails, so require positive inode evidence.
public_encryption_readback() {
    local image=$1 path info
    local socket=/usr/lib/systemd/system/uke-first-encryption.socket
    local wants=/etc/systemd/system/plasma-setup.service.wants
    [[ -f $image && ! -L $image ]] || return 1
    for path in "$socket" /usr/lib/systemd/system/uke-first-encryption@.service \
                /usr/share/plasma/packages/org.uke.plasmasetup.encryption/{metadata.json,contents/ui/main.qml} \
                /usr/lib64/qt6/qml/org/uke/FirstSetup/{qmldir,libuke_first_setup.so} \
                /usr/libexec/uke-control-qt/{first-setup-ready,root-encryption}; do
        info=$(LC_ALL=C debugfs -R "stat $path" "$image" 2>/dev/null) || return 1
        if ! grep -Eq '^Inode: +[0-9]+ +Type: regular ' <<<"$info" ||
            ! grep -Eq '^User: +0 +Group: +0 .*Size: +[1-9][0-9]*$' <<<"$info"; then
            echo "Invalid serialized encryption file: $path" >&2
            return 1
        fi
        if [[ $path == /usr/libexec/* ]]; then
            grep -Eq 'Mode: +0755 ' <<<"$info" || return 1
        fi
    done
    info=$(LC_ALL=C debugfs -R 'stat /etc/uke-first-encryption' "$image" 2>/dev/null) || return 1
    grep -Eq '^Inode: +[0-9]+ +Type: regular +Mode: +0644 ' <<<"$info" || return 1
    grep -Eq '^User: +0 +Group: +0 .*Size: +0$' <<<"$info" || return 1
    grep -Eq '^Links: +1 ' <<<"$info" || return 1
    info=$(LC_ALL=C debugfs -R "stat $wants/uke-first-encryption.socket" "$image" 2>/dev/null) || return 1
    grep -Fxq "Fast link dest: \"$socket\"" <<<"$info" || return 1
    info=$(LC_ALL=C debugfs -R 'ls -p /etc' "$image" 2>/dev/null) || return 1
    grep -Fq '/uke-first-encryption/' <<<"$info" &&
        ! grep -Fq '/plasma-setup-done/' <<<"$info"
}

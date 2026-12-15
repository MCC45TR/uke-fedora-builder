#!/usr/bin/env bash
# Install only on a newly composed, compatible first-run root.
public_first_encryption() {
    local root=$1 desktop=$2 channel=$3 fs=$4 release=$5 dir path dest wants
    case $desktop in kde|plasma-mobile|nextkde) ;; *) return 0 ;; esac
    [[ $channel == dev && $fs == ext4 ]] || return 0
    [[ $release =~ ^[0-9]+[.][0-9]+[.][0-9]+-[0-9]+-unstable$ ]] || return 1
    [[ -d $root && ! -L $root && $(realpath -e "$root") != / ]] || return 1
    for path in etc etc/systemd etc/systemd/system etc/systemd/system/plasma-setup.service.wants etc/systemd/system/uke-first-encryption@.service.d \
                usr usr/share usr/share/plasma usr/share/plasma/packages; do
        [[ ! -L $root/$path && ( ! -e $root/$path || -d $root/$path ) ]] || return 1
    done
    for path in etc/plasma-setup-done etc/uke-first-encryption run/uke-hwkm-active; do
        [[ ! -e $root/$path && ! -L $root/$path ]] || return 1
    done
    [[ $(awk '$1=="UID_MIN" {print $2}' "$root/etc/login.defs") == 1000 ]] || return 1
    awk -F: '$3>=1000 && $3<=60000 {exit 1} $1=="plasma-setup" && $3>0 && $3<1000 {found=1}
             END {if (!found) exit 1}' "$root/etc/passwd" || return 1
    for path in usr/libexec/senemos-uke/"$release"/{root-setup,root-convert,root-shutdown,root-policy,uke-hwkm-luks} \
                usr/libexec/uke-control-qt/root-encryption usr/lib/pam.d/uke-root-encryption \
                usr/lib64/qt6/qml/org/uke/FirstSetup/{qmldir,libuke_first_setup.so} \
                usr/lib/systemd/system/uke-first-encryption{.socket,@.service} \
                usr/share/plasma/packages/org.kde.plasmasetup.{account,finished}/metadata.json; do
        [[ -s $root/$path && ! -L $root/$path ]] || { echo "Missing enrollment input $path" >&2; return 1; }
    done
    [[ -x $root/usr/libexec/senemos-uke/$release/root-setup && -x $root/usr/libexec/uke-control-qt/root-encryption ]] || return 1
    rpm --root "$root" -q --whatprovides 'uke-control(hwkm-root-v1)' >/dev/null || return 1
    dir=$(dirname "$(realpath -e "${BASH_SOURCE[0]}")")/plasma-encryption
    dest=$root/usr/share/plasma/packages/org.uke.plasmasetup.encryption
    wants=$root/etc/systemd/system/plasma-setup.service.wants
    [[ ! -e $dest && ! -L $dest ]] || return 1
    install -Dm644 "$dir/metadata.json" "$dest/metadata.json" || return
    install -Dm644 "$dir/contents/ui/main.qml" "$dest/contents/ui/main.qml" || return
    install -d -m755 "$wants" || return
    ln -s /usr/lib/systemd/system/uke-first-encryption.socket "$wants/uke-first-encryption.socket" || return
    # A withdrawn or expired request must not leave boot health degraded.
    local dropin=$root/etc/systemd/system/uke-first-encryption@.service.d
    install -d -m755 "$dropin" || return
    [[ ! -e $dropin/10-setup.conf && ! -L $dropin/10-setup.conf ]] || return 1
    local guard=$root/usr/libexec/uke-control-qt/first-setup-ready
    [[ ! -e $guard && ! -L $guard && ! -L $root/usr/libexec && ! -L $root/usr/libexec/uke-control-qt ]] || return 1
    install -m755 "$dir/check-ready" "$guard" || return
    printf '[Service]\nExecCondition=/usr/libexec/uke-control-qt/first-setup-ready\nSuccessExitStatus=75\n' > "$dropin/10-setup.conf" || return
    install -m644 /dev/null "$root/etc/uke-first-encryption"
}

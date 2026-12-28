#!/usr/bin/env bash
# Configure an owned offline root; never mount or repair userdata.
set +x
set -Eeuo pipefail
trap 'printf "UKE_RESCUE_CONFIG_FAILED: line=%s status=%s\n" "$LINENO" "$?" >&2' ERR
(( $# >= 1 && $# <= 3 ))
[[ $(id -u) == 0 && -d $1 && ! -L $1 ]]
root=$(realpath "$1")
profile=${2:-userdata}
here=$(cd -- "$(dirname -- "$0")" && pwd)
[[ $root != / && -f $root/usr/lib/os-release && -x $root/usr/bin/systemctl && -f $root/etc/shadow ]]
[[ -z $(find "$root/proc" -mindepth 1 -maxdepth 1 -print -quit) ]]
if [[ $profile == usb-console ]]; then
    [[ $# == 3 && $(realpath -e -- "$3") == "$3" && -f $3 && ! -L $3 &&
       $(stat -c '%u:%g:%a:%h' -- "$3") =~ ^0:0:[46]00:1$ ]]
    # shellcheck source=src/image/rescue-admin-policy.sh
    source "$here/rescue-admin-policy.sh"
    operator_hash=$(uke_rescue_usb_operator_hash "$3")
else
    (( $# <= 2 ))
    [[ $profile == userdata || $profile == linux ]]
fi
mkdir -p "$root/etc/systemd/system" "$root/etc/systemd/system-generators" "$root/etc/systemd/journald.conf.d" "$root/etc/ssh/sshd_config.d"
cat > "$root/etc/fstab" <<'FSTAB'
LABEL=FEDORA_RESCUE / ext4 ro 0 0
tmpfs /var tmpfs nosuid,nodev,mode=0755,size=64M 0 0
tmpfs /tmp tmpfs nosuid,nodev,mode=1777,size=32M 0 0
FSTAB
cat > "$root/etc/systemd/journald.conf.d/40-uke-rescue.conf" <<'CONF'
[Journal]
Storage=volatile
RuntimeMaxUse=8M
RuntimeKeepFree=32M
RateLimitIntervalSec=30s
RateLimitBurst=100
CONF
# A rescue image never brings up a network listener with a generic credential.
cat > "$root/etc/ssh/sshd_config.d/40-uke-rescue.conf" <<'CONF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
AuthorizedKeysFile /run/uke-rescue/authorized_keys
HostKey /run/uke-rescue/ssh_host_ed25519_key
CONF
for unit in sshd.service sshd.socket sshd-keygen.target systemd-networkd.service systemd-networkd.socket systemd-firstboot.service systemd-pstore.service; do
    ln -sfn /dev/null "$root/etc/systemd/system/$unit"
done
for generator in systemd-gpt-auto-generator systemd-cryptsetup-generator systemd-hibernate-resume-generator; do
    ln -sfn /dev/null "$root/etc/systemd/system-generators/$generator"
done
if [[ $# == 3 ]]; then
    # Control services from the installed package can start swap, initialize
    # the installed root or stage a slot.
    for unit in uke-control.service ukectl.service uke-swap-ready.service \
        uke-install-profile.service uke-root-grow.service \
        uke-userdata-accept.service uke-userdata-stage.service uke-userdata-fallback.service \
        uke-control-cdc.service uke-control-setup-cdc.service uke-control-setup-cdc-finish.path \
        uke-control-setup-cdc-finish.service uke-control-setup-console.service \
        uke-cdc-acm.service uke-usb-recovery.service uke-usb-network.service \
        uke-usb-network-shell.service serial-getty@ttyGS0.service \
        systemd-boot-update.service systemd-bless-boot.service \
        dnf5-offline-transaction.service dnf-system-upgrade.service \
        packagekit.service packagekit-offline-update.service \
        systemd-sysupdate-update.timer systemd-sysupdate-update.service \
        systemd-sysupdate-reboot.timer systemd-sysupdate-reboot.service systemd-sysupdate.socket \
        systemd-sysupdated.service dbus-org.freedesktop.sysupdate1.service; do
        ln -sfnT /dev/null "$root/etc/systemd/system/$unit"
    done
    for generator in uke-offline-target-generator systemd-system-update-generator systemd-bless-boot-generator; do
        ln -sfnT /dev/null "$root/etc/systemd/system-generators/$generator"
    done
    # Control's USB udev hooks restart the normal gadgets directly. The rescue
    # console owns its own ttyGS0 and keeps the vendor firmware and IIO rules.
    mkdir -p "$root/etc/udev/rules.d"
    for rule in 90-uke-control-cdc.rules 91-uke-control-setup-cdc.rules 92-uke-usb-recovery.rules; do
        ln -sfnT /dev/null "$root/etc/udev/rules.d/$rule"
    done
fi
ln -sfn /usr/lib/systemd/system/rescue.target "$root/etc/systemd/system/default.target"
# Original systemd/sulogin remains the console boundary. No unauthenticated
# force shell, persistent credential, automatic repair or plaintext unlock key.
chroot "$root" /usr/sbin/usermod --lock root
# A dedicated USB rescue console authenticates the installed primary wheel
# administrator through original sulogin in a private mount namespace. The
# rescue disk's root account stays locked and network services stay disabled.
install -Dm755 "$here/rescue-console-login.sh" "$root/usr/libexec/uke-rescue/console-login"
install -m644 "$here/rescue-admin-policy.sh" "$here/select-uke-userdata.sh" "$root/usr/libexec/uke-rescue/"
credential_source=$root/usr/libexec/uke-rescue/credential-source
[[ ! -e $credential_source && ! -L $credential_source ]]
if [[ $profile != userdata ]]; then
    printf '%s\n' "$profile" > "$credential_source"
    chmod 0444 "$credential_source"
fi
if [[ $profile == usb-console ]]; then
    install -d -m0755 "$root/usr/lib/uke-rescue" "$root/etc/systemd/system/rescue.service.d"
    hash_file=$root/usr/lib/uke-rescue/operator-password-hash
    [[ ! -e $hash_file && ! -L $hash_file ]]
    (umask 0377; set -o noclobber; printf '%s\n' "$operator_hash" > "$hash_file")
    unset operator_hash
    install -m0644 "$here/40-uke-usb-console.conf" "$root/etc/systemd/system/rescue.service.d/"
    if [[ -x $root/usr/bin/uke-recoveryctl ]]; then
        mkdir -p -- "$root/etc/modules-load.d"
        printf 'libcomposite\n' > "$root/etc/modules-load.d/40-uke-usb-observation.conf"
    fi
else
    mkdir -p "$root/etc/modprobe.d" "$root/etc/systemd/system/rescue.target.wants"
    install -m644 "$here/40-uke-rescue-serial.conf" "$root/etc/modprobe.d/"
    install -m644 "$here/"uke-rescue-{usb,console}.service "$root/etc/systemd/system/"
    ln -s ../uke-rescue-usb.service "$root/etc/systemd/system/rescue.target.wants/uke-rescue-usb.service"
    ln -s ../uke-rescue-console.service "$root/etc/systemd/system/rescue.target.wants/uke-rescue-console.service"
fi
printf 'uke-rescue\n' > "$root/etc/hostname"
: > "$root/etc/machine-id"
[[ ! -L $root/var/lib/dbus/machine-id ]] || unlink "$root/var/lib/dbus/machine-id"
if [[ -f $root/var/lib/dbus/machine-id ]]; then : > "$root/var/lib/dbus/machine-id"; fi
find "$root/etc/ssh" -maxdepth 1 -type f -name 'ssh_host_*' -delete
[[ ! -e $root/root/.ssh/authorized_keys && ! -e $root/root/.bash_history ]]
awk -F: '$1=="root" && $2 ~ /^[!*]/ {found++} END {exit found!=1}' "$root/etc/shadow"

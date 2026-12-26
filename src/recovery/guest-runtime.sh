#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Source from runtime.sh. The standalone services execute in a separate RAM
# root. Bundle only stock Fedora executables, their ELF closure and Wi-Fi plugin.
guest_bundle(){
 local path=$1 source=$2 lib
 [[ ! -f $root/guest/$path ]] || return 0
 install -Dm755 "$source" "$root/guest/$path"
 readelf -h "$root/guest/$path" | grep -q "Machine:.*$guest_machine"
 while read -r lib; do
   if [[ -f $sys/usr/lib64/$lib ]]; then guest_bundle "usr/lib64/$lib" "$sys/usr/lib64/$lib"
   else guest_bundle "usr/lib/$lib" "$sys/usr/lib/$lib";fi
 done < <(readelf -d "$root/guest/$path"|awk '/NEEDED/{gsub(/[][]/,"",$5); print $5}')
}
guest_bundle usr/bin/uke-guest-shell "$app"
if [[ $guest_machine == AArch64 ]];then guest_bundle usr/lib/ld-linux-aarch64.so.1 "$sys/usr/lib/ld-linux-aarch64.so.1";fi
for name in pam_unix pam_deny;do guest_bundle "usr/lib64/security/$name.so" "$sys/usr/lib64/security/$name.so";done
for cmd in unix_chkpwd dbus-daemon NetworkManager nmcli wpa_supplicant ip unshare timeout sshd ssh-keygen ssh-keyscan;do
 guest_bundle "usr/bin/$cmd" "$sys/usr/bin/$cmd"
done
for cmd in sshd-session sshd-auth;do
 guest_bundle "usr/libexec/openssh/$cmd" "$sys/usr/libexec/openssh/$cmd"
done
for f in "$sys"/usr/lib64/NetworkManager/*/libnm-device-plugin-wifi.so;do
 guest_bundle "${f#"$sys"/}" "$f"
done
install -Dm644 "$sys/etc/crypto-policies/back-ends/opensshserver.config" "$root/guest/usr/share/recovery-sshd.conf"
test -L "$root/guest/usr/sbin" || ln -s bin "$root/guest/usr/sbin"
mkdir -p "$root/guest/usr/lib"
install -d -m0711 "$root/guest/usr/share/empty.sshd"

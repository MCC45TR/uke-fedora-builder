#!/usr/bin/bash
# One-time enrollment on first boot of the Mobile profile, before the greeter.
# Recovery atomically publishes a salted verifier. No plaintext or shell input.
set -euo pipefail
set +x
umask 077
export LC_ALL=C
dir=/etc/uke-mobile-enrollment
cd "$dir"
[[ $(pwd -P) == "$dir" && $(stat -c '%u:%g:%a' .) == 0:0:700 ]]
[[ -f pending && ! -L pending && $(stat -c '%u:%g:%a:%h' pending) == 0:0:600:1 ]]
[[ $(<pending) == uke-mobile-v1 && ! -e complete ]]
[[ -f request && ! -L request && $(stat -c '%u:%g:%a:%h' request) == 0:0:600:1 ]]
(( $(stat -c %s request) < 256 ))
mapfile -t fields <request
[[ ${#fields[@]} == 2 ]]
name=${fields[0]}
hash=${fields[1]}
unset fields
[[ $name =~ ^[a-z][a-z0-9_-]{0,30}$ && $hash =~ ^\$y\$[./a-zA-Z0-9]+\$[./a-zA-Z0-9]{16,64}\$[./a-zA-Z0-9]{43}$ ]]
case $name in root|daemon|bin|wheel|nobody|recovery|systemd|sshd|dbus) exit 1;; esac
[[ -d /home && ! -L /home && ! -e /etc/plasma-setup-done ]]
awk -F: '$1=="root" && $2~/^[!*]/ {found=1} END {exit !found}' /etc/shadow
if [[ ! -e creating ]]; then
    [[ ! -L creating && ! -e /home/$name && ! -L /home/$name ]]
    awk -F: '$3>=1000 && $3!=65534 {exit 1}' /etc/passwd
    if getent passwd "$name" >/dev/null || getent group "$name" >/dev/null; then exit 1; fi
    printf '%s\n' "$name" >creating
    sync -f .
fi
[[ -f creating && ! -L creating && $(stat -c "%u:%g:%a:%h" creating) == 0:0:600:1 && $(<creating) == "$name" ]]
if ! getent passwd "$name" >/dev/null; then
    [[ ! -e /home/$name && ! -L /home/$name ]]
    useradd --create-home --uid 1000 --user-group --groups wheel "$name"
fi
awk -F: -v u="$name" '$3>=1000 && $3!=65534 {if($1!=u||$3!=1000||$6!="/home/"u)exit 1; n++} END{if(n!=1)exit 1}' /etc/passwd
[[ -d /home/$name && ! -L /home/$name && $(stat -c %u "/home/$name") == 1000 ]]
id -nG "$name" | tr ' ' '\n' | grep -Fx wheel >/dev/null
# Recover safely after an interruption. Never replace an active password.
current=$(awk -F: -v u="$name" '$1==u {print $2}' /etc/shadow)
if [[ $current != "$hash" ]];then
    [[ $current == '!' || $current == '!!' ]]
    printf '%s:%s\n' "$name" "$hash" | chpasswd --encrypted
fi
[[ $(awk -F: -v u="$name" '$1==u {print $2}' /etc/shadow) == "$hash" ]]
unset hash current
sync -f /etc/shadow
mv -T pending complete
unlink request
unlink creating
sync -f .

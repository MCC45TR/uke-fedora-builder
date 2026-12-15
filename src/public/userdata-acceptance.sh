#!/usr/bin/env bash
# Ensure fresh singleboot images start the signed health watcher even when
# the installroot transaction did not apply the systemd preset.
public_userdata_acceptance() {
    local root=$1 unit=uke-userdata-accept.service
    [[ -d $root && ! -L $root && $(realpath -e "$root") != / ]] || return 1
    local service=$root/usr/lib/systemd/system/$unit
    [[ -f $service && ! -L $service && -x $root/usr/bin/uke-kernel-update ]] || return 1
    grep -Fxq 'ExecStart=/usr/bin/uke-kernel-update boot-watch' "$service" || return 1
    grep -Fxq 'OnFailure=uke-userdata-fallback.service' "$service" || return 1
    systemctl --root="$root" enable "$unit" || return 1
    [[ $(systemctl --root="$root" is-enabled "$unit") == enabled &&
       $(readlink "$root/etc/systemd/system/graphical.target.wants/$unit") == "/usr/lib/systemd/system/$unit" ]]
}

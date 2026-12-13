#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Run on the admitted tablet after installing the matching signed RPM.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 0 && $EUID == 0 && $(uname -m) == aarch64 ]]
[[ $(tr '\0' '\n' </proc/device-tree/compatible | sed -n '1p') == xiaomi,uke ]]
release=$(uname -r)
recipe=/usr/share/uke-verified-rescue/recipe.json
mapper=uke-verified-rescue
device=/dev/mapper/$mapper
[[ $(rpm -qf --qf '%{NAME}' -- "$recipe") == uke-verified-rescue ]]
jq -e --arg release "$release" '.kernel_release==$release' "$recipe" >/dev/null
bytes=$(jq -er '.layout.data_bytes | select(.>0 and .<=1073741824 and .%4096==0)' "$recipe")
if dmsetup info "$mapper" >/dev/null 2>&1; then
    echo 'Close the existing recovery mapping before this test.' >&2
    exit 1
fi
work=$(mktemp -d /run/uke-verified-rescue-test.XXXXXXXX)
identity=
mounted=false
mapping_identity() {
    dmsetup info -c --noheadings -o major,minor,uuid "$mapper"
}
cleanup() {
    local status=$?
    trap - EXIT
    if [[ $mounted == true ]]; then umount "$work" || status=1; fi
    if [[ -n $identity ]]; then
        if [[ $(mapping_identity) == "$identity" ]]; then
            veritysetup close "$mapper" || status=1
        else
            status=1
        fi
    fi
    rmdir "$work" || status=1
    exit "$status"
}
trap cleanup EXIT
uke-verified-rescue open
identity=$(mapping_identity)
[[ -n $identity ]]
udevadm settle --timeout=10
[[ $(blockdev --getro "$device") == 1 && $(blockdev --getsize64 "$device") == "$bytes" ]]
dmsetup status "$mapper" | awk '$1==0 && $3=="verity" && $4=="V" {ok++} END {exit ok!=1}'
dd if="$device" of=/dev/null bs=4M status=none
mount -t ext4 -o ro,noload,nodev,nosuid,noexec "$device" "$work"
mounted=true
[[ -f $work/usr/lib/os-release && -d $work/usr/lib/modules/$release ]]
grep -Fx 'ID=fedora' "$work/usr/lib/os-release"
printf 'Verified read-only Fedora rescue blocks and matching module tree for %s.\n' "$release"

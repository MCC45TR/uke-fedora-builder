#!/usr/bin/env bash
# Linux+Android preflight. Never create a GPT, select a slot or send a flash.
set -Eeuo pipefail
export LC_ALL=C
[[ $# == 3 && $1 =~ ^[A-Za-z0-9._-]{1,128}$ && $2 =~ ^[1-9][0-9]{0,11}$ && $3 =~ ^[1-9][0-9]{0,11}$ ]] ||
    { echo "Usage: $0 SERIAL ESP_RAW_BYTES LINUX_RAW_BYTES" >&2; exit 2; }
serial=$1
read_var() {
    local result
    result=$(fastboot -s "$serial" getvar "$1" 2>&1) || return 1
    awk -v prefix="$1: " '
        { sub(/^\(bootloader\)[[:space:]]*/, ""); sub(/[[:space:]]+$/, "") }
        index($0,prefix)==1 { n++; print substr($0,length(prefix)+1) }
        END { exit n!=1 }' <<< "$result"
}
[[ $(read_var product) == uke && $(read_var is-userspace) == no &&
   $(read_var slot-count) == 2 && $(read_var current-slot) =~ ^[ab]$ &&
   $(read_var snapshot-update-status) == none ]] || { echo 'Unverified Uke bootloader state.' >&2; exit 1; }
esp=$(read_var partition-size:esp) || esp=''
linux=$(read_var partition-size:linux) || linux=''
if [[ ! $esp =~ ^0x[[:xdigit:]]{1,16}$ || ! $linux =~ ^0x[[:xdigit:]]{1,16}$ ]] || ((esp<=0 || linux<=0)); then
    cat >&2 <<'MESSAGE'
ERROR: Required Linux partitions were not found.

This installation requires the 'esp' and 'linux' partitions.
Please use the Uke installation script to create the required
partitions before running fastboot update.

No partitions have been modified.
MESSAGE
    exit 1
fi
((esp >= $2 && linux >= $3 && esp%4096==0 && linux%4096==0)) ||
    { echo 'Invalid or insufficient partition capacity. No partitions have been modified.' >&2; exit 1; }
printf 'Existing esp (%d bytes) and linux (%d bytes) fit. No changes made.\n' "$esp" "$linux"

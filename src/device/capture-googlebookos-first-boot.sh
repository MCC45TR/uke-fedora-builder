#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

if [[ $# != 1 || -e $1 || -L $1 ]]; then
    printf 'Usage: %s NEW_LOG_FILE\n' "${0##*/}" >&2
    exit 64
fi
log=$1
set -o noclobber
exec 3>"$log"
printf 'Waiting for the Uke GBOS first boot log USB device.\n' >&2
deadline=$((SECONDS + 240))
while (( SECONDS < deadline )); do
    for serial in /sys/class/tty/ttyACM*; do
        [[ -e $serial ]] || continue
        parent=$(realpath -e -- "$serial/device") || continue
        parent=${parent%/*}
        [[ -r $parent/idVendor && -r $parent/idProduct && -r $parent/product ]] || continue
        [[ $(<"$parent/idVendor") == 1d6b && $(<"$parent/idProduct") == 0104 &&
            $(<"$parent/product") == 'Uke GBOS first boot log' ]] || continue
        port=/dev/${serial##*/}
        [[ -c $port ]] || continue
        timeout 3 stty -F "$port" raw -echo -hupcl || exit 1
        result=0
        timeout "$((deadline - SECONDS + 1))" head -c 33554432 "$port" >&3 || result=$?
        if [[ ! -s $log ]]; then
            printf 'The USB device appeared but sent no log data.\n' >&2
            exit 1
        fi
        if (( result == 0 || result == 124 )); then
            printf 'Saved %s\n' "$log" >&2
            exit 0
        fi
        printf 'The serial stream ended early. Partial log saved to %s.\n' "$log" >&2
        exit "$result"
    done
    sleep 0.25
done
printf 'The first boot USB device did not appear within 240 seconds.\n' >&2
exit 1

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Request GPT metadata over the dedicated Senemos USB serial channel.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 3 && -c $1 ]] || {
    printf 'Usage: %s SERIAL_DEVICE GPT_TOOL NEW_OUTPUT_DIR\n' "${0##*/}" >&2
    exit 2
}
port=$(realpath -e -- "$1")
here=$(cd -- "$(dirname -- "$0")" && pwd)
tty_settings=$(stty -F "$port" -g)
work=$(mktemp -d)
trap 'stty -F "$port" "$tty_settings" 2>/dev/null || :; find "$work" -depth -delete' EXIT
stty -F "$port" raw -echo clocal -crtscts
exec 3<> "$port"
printf 'GET GPT1\n' >&3
capture=$work/capture.bin
IFS= read -r -u 3 -t 6 -n 32 version
[[ $version == 'UKE-GPT-CAPTURE 1' ]]
IFS= read -r -u 3 -t 6 -n 129 geometry
# Apply the importer's geometry bounds before computing the read size.
invalid_geometry() { printf 'Invalid GPT capture geometry.\n' >&2; exit 1; }
[[ $geometry =~ ^(512|4096)\ ([1-9][0-9]{4,11})\ (-|[a-f0-9]{64})$ ]] || invalid_geometry
sector=${BASH_REMATCH[1]} capacity=${BASH_REMATCH[2]}
(( capacity <= 549755813888 && capacity % sector == 0 && capacity / sector >= 128 )) ||
    invalid_geometry
printf '%s\n' "$version" "$geometry" > "$capture"
for ((i=0; i<5; ++i)); do
    IFS= read -r -u 3 -t 6 -n 129 header
    [[ ${#header} -le 128 ]]
    printf '%s\n' "$header" >> "$capture"
done
bytes=$((3*sector+32768))
timeout 15 dd bs="$bytes" count=1 iflag=fullblock status=none <&3 >> "$capture"
exec 3>&-
bash "$here/plan-host-gpt.sh" "$2" - capture "$capture" "$3"

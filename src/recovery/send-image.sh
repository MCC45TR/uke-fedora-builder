#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# The operator selects the specific recovery serial device after confirmation.
set -euo pipefail
port=$(realpath -e "${1:?recovery ttyACM device}")
image=$(realpath -e "${2:?signed reset bundle}")
[[ $port =~ ^/dev/ttyACM[0-9]+$ && -c $port && -f $image && $(head -c8 "$image") == UKERST01 ]]
sys=$(realpath -e "/sys/class/tty/${port##*/}/device/..")
[[ $(<"$sys/idVendor") == 1d6b && $(<"$sys/idProduct") == 0104 ]]
stty -F "$port" raw -echo clocal
cat "$image" >"$port"

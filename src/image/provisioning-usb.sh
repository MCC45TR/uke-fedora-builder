#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then exit 2; fi

uke_fastboot_usb_path() {
    local serial=$1 usb_devices=${2:-/sys/bus/usb/devices} entry current path match=
    for entry in "$usb_devices"/*; do
        [[ ${entry##*/} =~ ^[0-9]+-[0-9]+([.][0-9]+)*$ && -r $entry/serial ]] || continue
        read -r current < "$entry/serial" || continue
        [[ $current == "$serial" ]] || continue
        path=$(readlink -e -- "$entry") || continue
        [[ -z $match ]] || return 1
        match=$path
    done
    [[ -n $match ]] && printf '%s\n' "$match"
}

uke_provisioning_tty() {
    local usb_path=$1 tty_class=${2:-/sys/class/tty} entry interface match=
    local vendor product manufacturer
    read -r vendor 2>/dev/null < "$usb_path/idVendor" || return 1
    read -r product 2>/dev/null < "$usb_path/idProduct" || return 1
    read -r manufacturer 2>/dev/null < "$usb_path/manufacturer" || return 1
    [[ $vendor == 1d6b && $product == 0104 && $manufacturer == Senemos ]] || return 1
    for entry in "$tty_class"/ttyACM*; do
        [[ ${entry##*/} =~ ^ttyACM[0-9]+$ ]] || continue
        interface=$(readlink -e -- "$entry/device") || continue
        [[ ${interface%/*} == "$usb_path" ]] || continue
        [[ -z $match ]] || return 1
        match=${entry##*/}
    done
    [[ -n $match ]] && printf '/dev/%s\n' "$match"
}

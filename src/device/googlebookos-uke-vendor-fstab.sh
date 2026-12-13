#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C

check=false
if [[ ${1:-} == --check ]]; then
    check=true
    shift
fi
wrapped=false
if [[ ${1:-} == --hardware-wrapped-keys ]]; then
    wrapped=true
    shift
fi
[[ $# == 1 && -f $1 && ! -L $1 ]] || {
    printf 'Usage: %s [--check] [--hardware-wrapped-keys] VENDOR_FSTAB\n' "${0##*/}" >&2
    exit 2
}

# Keep the Android mount contract and leave OEM firmware and calibration
# mounts to the fitted Uke vendor configuration.
awk -v check="$check" -v wrapped="$wrapped" '
    BEGIN {
        count = split("system vendor system_dlkm product system_ext vendor_dlkm", names)
        for (i = 1; i <= count; i++) logical[names[i]] = 1
        count = split("boot init_boot vendor_boot vbmeta misc", names)
        for (i = 1; i <= count; i++) physical["/" names[i]] = names[i]
        userdata_flags = "wait,check,quota,formattable,latemount,fileencryption=aes-256-xts:aes-256-cts,keydirectory=/metadata/vold/metadata_encryption,fsverity,reservedsize=128M,checkpoint=block"
        userdata_mount = "rw,nodev,noatime,nosuid,errors=panic"
        wrapped_flags = userdata_flags
        sub(/fileencryption=aes-256-xts:aes-256-cts,/,
            "fileencryption=aes-256-xts:aes-256-cts:v2+inlinecrypt_optimized+wrappedkey,metadata_encryption=aes-256-xts:wrappedkey,", wrapped_flags)
        wrapped_mount = userdata_mount ",inlinecrypt"
    }
    function keep(name, valid) {
        if (NF != 5 || !valid || ++seen[name] != 1) {
            printf "Invalid or repeated vendor fstab entry for %s\n", name > "/dev/stderr"
            failed = 1
            return
        }
        print $0
    }
    NF == 0 || $1 ~ /^#/ { next }
    $1 in logical && $3 == "erofs" {
        keep("/" $1, $2 == "/" $1 && $4 == "ro" && $5 == "wait,logical,first_stage_mount,slotselect,avb=vbmeta")
    }
    $2 in physical {
        name = physical[$2]
        flags = "slotselect,avb=" name ",first_stage_mount"
        if (name == "vbmeta") flags = "slotselect,first_stage_mount"
        if (name == "misc") flags = "defaults"
        keep($2, $1 == "/dev/block/by-name/" name && $3 == "emmc" && $4 == "defaults" && $5 == flags)
    }
    $2 == "/metadata" {
        keep($2, $1 == "/dev/block/by-name/metadata" && $3 == "ext4" &&
            $4 == "noatime,nosuid,nodev,discard,data=journal,commit=1" && $5 == "wait,formattable,first_stage_mount,check")
    }
    $2 == "/data" {
        wrapped_input = check == "true" && wrapped == "true"
        valid = $1 == "/dev/block/by-name/userdata" && $3 == "ext4" &&
            $4 == (wrapped_input ? wrapped_mount : userdata_mount) &&
            $5 == (wrapped_input ? wrapped_flags : userdata_flags)
        if (wrapped == "true" && !wrapped_input && NF == 5 && valid) {
            $4 = wrapped_mount
            $5 = wrapped_flags
        }
        keep($2, valid)
    }
    END {
        for (partition in logical) if (seen["/" partition] != 1) failed = 1
        for (mountpoint in physical) if (seen[mountpoint] != 1) failed = 1
        if (seen["/metadata"] != 1 || seen["/data"] != 1) failed = 1
        if (failed) print "Vendor fstab does not supply the complete Uke mount contract" > "/dev/stderr"
        exit failed
    }
' "$1"

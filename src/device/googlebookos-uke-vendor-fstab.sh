#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C

[[ $# == 1 && -f $1 && ! -L $1 ]] || {
    printf 'Usage: %s VENDOR_FSTAB\n' "${0##*/}" >&2
    exit 2
}

# Keep the Android mount contract and leave OEM firmware and calibration
# mounts to the fitted Uke vendor configuration.
awk '
    BEGIN {
        count = split("system vendor system_dlkm product system_ext vendor_dlkm", names)
        for (i = 1; i <= count; i++) logical[names[i]] = 1
        count = split("boot init_boot vendor_boot vbmeta misc", names)
        for (i = 1; i <= count; i++) physical["/" names[i]] = names[i]
        userdata_flags = "wait,check,quota,formattable,latemount,fileencryption=aes-256-xts:aes-256-cts,keydirectory=/metadata/vold/metadata_encryption,fsverity,reservedsize=128M,checkpoint=block"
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
        keep($2, $1 == "/dev/block/by-name/userdata" && $3 == "ext4" &&
            $4 == "rw,nodev,noatime,nosuid,errors=panic" && $5 == userdata_flags)
    }
    END {
        for (partition in logical) if (seen["/" partition] != 1) failed = 1
        for (mountpoint in physical) if (seen[mountpoint] != 1) failed = 1
        if (seen["/metadata"] != 1 || seen["/data"] != 1) failed = 1
        if (failed) print "Vendor fstab does not supply the complete Uke mount contract" > "/dev/stderr"
        exit failed
    }
' "$1"

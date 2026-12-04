#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare the fstab for an offline Fedora clone on the dedicated Uke Linux partition.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 2 || $# == 3 ]] || {
    printf 'Usage: %s COPIED_FSTAB NEW_FSTAB [SOURCE_EXT4_UUID]\n' "${0##*/}" >&2
    exit 2
}
input=$1
output=$2
source_uuid=${3:-}
[[ $# == 2 || $source_uuid =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]]
[[ -f $input && ! -L $input && ! -e $output && ! -L $output ]]
[[ $(stat -c %s -- "$input") -le 65536 ]]
scratch=$(mktemp -- "$(dirname -- "$output")/.uke-fstab.XXXXXXXX")
trap 'unlink -- "$scratch"' EXIT

awk -v source_uuid="$source_uuid" '
    function refuse(message) {
        print "Fedora migration fstab: " message > "/dev/stderr"
        failed = 1
        exit 1
    }
    function uses_source_uuid(locator) {
        return source_uuid != "" &&
            sub(/^(UUID=|\/dev\/disk\/by-uuid\/)/, "", locator) &&
            tolower(locator) == tolower(source_uuid)
    }
    /^[[:blank:]]*(#|$)/ { print; next }
    {
        line = $0
        comment = ""
        if (match(line, /[[:blank:]]+#.*$/)) {
            comment = substr(line, RSTART)
            line = substr(line, 1, RSTART - 1)
        }
        $0 = line
        locator = $1
        if (locator ~ /^(PARTLABEL|LABEL|UUID)="[[:alnum:]_-]+"$/) gsub(/"/, "", locator)
        if ($2 != "/") {
            if (locator ~ /^(PARTLABEL|LABEL)=(userdata|metadata)$/ ||
                locator ~ /^\/dev\/(disk\/by-(partlabel|label)|block\/(bootdevice\/)?by-name)\/(userdata|metadata)$/)
                refuse("a separate entry refers to Android userdata or metadata")
            if (uses_source_uuid(locator) || locator == "LABEL=UKE_LINUX" ||
                locator == "/dev/disk/by-label/UKE_LINUX")
                refuse("a separate entry refers to the Fedora source filesystem")
            print line comment
            next
        }

        if (++roots != 1) refuse("more than one root mount")
        if ($3 != "ext4" || (locator != "PARTLABEL=userdata" && locator != "PARTLABEL=linux" &&
                locator != "LABEL=UKE_LINUX" && !uses_source_uuid(locator)))
            refuse("root must be a recognized Uke ext4 profile")
        if (NF < 4 || NF > 6 || (NF >= 5 && $5 !~ /^[0-9]+$/) || (NF == 6 && $6 !~ /^[0-9]+$/))
            refuse("invalid root mount fields")

        options = ""
        count = split($4, mount_options, ",")
        for (i = 1; i <= count; ++i) {
            option = mount_options[i]
            if (option == "" || option ~ /^x-systemd\.(makefs($|=)|growfs=)/)
                refuse("invalid or formatting root mount option")
            if (option != "x-systemd.growfs")
                options = options (options == "" ? "" : ",") option
        }
        if (options == "") options = "defaults"
        printf "PARTLABEL=linux / ext4 %s %s %s%s\n", options, (NF >= 5 ? $5 : "0"), (NF == 6 ? $6 : "0"), comment
    }
    END {
        if (!failed && roots != 1) refuse("no root mount")
    }
' < "$input" > "$scratch"
ln -T -- "$scratch" "$output"

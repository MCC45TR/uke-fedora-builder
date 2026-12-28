#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

readonly -a googlebookos_logical_partitions=(system vendor product system_ext system_dlkm vendor_dlkm)

googlebookos_logical_partition() {
    local name
    for name in "${googlebookos_logical_partitions[@]}"; do
        [[ $name == "$1" ]] && return 0
    done
    return 1
}

googlebookos_logical_hashtree() {
    local image=$1 partition=$2 footer
    googlebookos_logical_partition "$partition" || return 1
    [[ -s $image && -f $image && ! -L $image ]] || return 1
    [[ $(od -An -tx1 -j 1024 -N4 -- "$image" | tr -d ' \n') == e2e1f5e0 ]] || return 1
    footer=$(avbtool info_image --image "$image") || return 1
    [[ $(grep -c '^    Hashtree descriptor:$' <<< "$footer") == 1 &&
       $(sed -n 's/^      Partition Name: *//p' <<< "$footer") == "$partition" &&
       $(sed -n 's/^Flags: *//p' <<< "$footer") == 0 &&
       $(sed -n 's/^      Flags: *//p' <<< "$footer") == 0 ]]
}

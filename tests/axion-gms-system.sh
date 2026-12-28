#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Exercise the filesystem transform in isolation, with the original binary.
# This control produces no signing receipt or release artifact.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 2 ]] || { echo "Usage: ${0##*/} STOCK_SYSTEM VERITYSETUP" >&2; exit 64; }
stock=$(realpath -e -- "$1")
verity=$(realpath -e -- "$2")
here=$(cd -- "$(dirname -- "$0")/../src/device/axionos" && pwd)
lock=$here/uke-2.9-20261208-gms/system.json
tmp=$(mktemp -d)
trap 'find "$tmp" -depth -delete' EXIT
cd "$tmp"
[[ $(sha256sum < "$stock" | cut -d ' ' -f1) == "$(jq -er .stock_system.image_sha256 "$lock")" ]]
expected=$(jq -er .stock_system.init_sha256 "$lock")
debugfs -R 'dump /system/bin/init original' "$stock" 2>readback.log
bash "$here/check-uke-system-init-abi.sh" "$stock" original "$expected"
if bash "$here/check-uke-system-init-abi.sh" "$stock" /bin/sh "$expected" >/dev/null 2>&1; then exit 1; fi
# shellcheck source=src/device/axionos/replace-uke-system-init.sh
source "$here/replace-uke-system-init.sh"
# shellcheck source=src/device/axionos/refresh-uke-axion-verity.sh
source "$here/refresh-uke-axion-verity.sh"
for run in first second; do
    mkdir "$run"
    (
        cd "$run"
        cp --reflink=auto -- "$stock" system.img
        chmod 0600 system.img
        cp ../original init
        replace_uke_system_init "$(jq -er .filesystem_epoch "$lock")"
        cmp ../original extracted
        sha256sum < system.img > before
    )
done
cmp first/before second/before
cd first
refresh_verity "$PWD/system.img" system
avbtool info_image --image system.img > after
old=$(jq -er .stock_system.verity_root "$lock")
new=$(<system.digest)
sed "s/$old/$new/" descriptor | cmp - after
echo 'December init filesystem metadata, repeatability and tree refresh passed'

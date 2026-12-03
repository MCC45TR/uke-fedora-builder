#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Omit the stock Updater package from a private AxionOS first-boot test image.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077
[[ $# == 3 ]] || {
    printf 'Usage: %s STOCK_SYSTEM_EXT_IMAGE VERITYSETUP NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
[[ -f $1 && ! -L $1 ]] || {
    printf 'A regular stock AxionOS system_ext image is required.\n' >&2
    exit 64
}
stock=$(realpath -e -- "$1")
verity=$(realpath -e -- "$2")
[[ ! -e $3 && ! -L $3 ]] || {
    printf 'A new output directory is required.\n' >&2
    exit 64
}
output=$(realpath -m -- "$3")
[[ -f $verity && -x $verity && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/p3-ota-isolation-lock.json
ota=$(jq -er '.ota_sha256' "$profile/logical-images.json")
epoch=$(jq -er '.filesystem_epoch' "$profile/logical-images.json")
[[ $epoch =~ ^[0-9]{1,10}$ ]]
read -r stock_sha updater_sha stock_bytes < <(jq -er --arg ota "$ota" '
    select(.schema_version == 1 and .ota_sha256 == $ota) |
    [.stock_system_ext_sha256, .updater_apk_sha256] as $hashes |
    select(all($hashes[]; test("^[a-f0-9]{64}$"))) |
    ($hashes + [.stock_system_ext_bytes]) | @tsv
' "$lock")
if [[ ! $stock_bytes =~ ^[0-9]{1,10}$ || $(stat -c %s -- "$stock") != "$stock_bytes" ]]; then
    printf 'Stock AxionOS system_ext image capacity mismatch.\n' >&2
    exit 1
fi

work=$(mktemp -d -- "${output%/*}/.axion-p3-ota.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd -- "$work"
mkdir result
image=result/system_ext.img
cp --reflink=auto --sparse=always -- "$stock" "$image"
if ! printf '%s  %s\n' "$stock_sha" "$image" | sha256sum --check --strict --status; then
    printf 'Stock AxionOS system_ext image digest mismatch.\n' >&2
    exit 1
fi
chmod 0600 "$image"
avbtool info_image --image "$image" > stock-avb
apk=/priv-app/Updater/Updater.apk
debugfs -R "stat $apk" "$image" > stock-updater.stat 2> debugfs.log
grep -Eq 'Type: regular +Mode: +0644 ' stock-updater.stat
grep -Eq '^Links: 1 ' stock-updater.stat
debugfs -R "dump $apk stock-updater.apk" "$image" 2>> debugfs.log
printf '%s  stock-updater.apk\n' "$updater_sha" | sha256sum --check --strict --status
for file in etc/build.prop etc/init/init.lineage-updater.rc etc/permissions/Updater.xml; do
    debugfs -R "dump /$file stock-${file##*/}" "$image" 2>> debugfs.log
    [[ -s stock-${file##*/} ]]
done

printf 'set_current_time @%s\nrm %s\n' "$epoch" "$apk" > edit.debugfs
debugfs -w -f edit.debugfs "$image" >> debugfs.log 2>&1
debugfs -R "stat $apk" "$image" > absent-updater.stat 2>&1
grep -Eq '^/priv-app/Updater/Updater[.]apk: File not found by ext2_lookup[[:space:]]*$' absent-updater.stat
for file in etc/build.prop etc/init/init.lineage-updater.rc etc/permissions/Updater.xml; do
    debugfs -R "dump /$file readback-${file##*/}" "$image" 2>> debugfs.log
    cmp "stock-${file##*/}" "readback-${file##*/}"
done
e2fsck -fn "$image"

source "$here/refresh-uke-axion-verity.sh"
refresh_verity "$image" system_ext
avbtool info_image --image "$image" > output-avb
cmp <(sed '/^ *Root Digest:/d' stock-avb) <(sed '/^ *Root Digest:/d' output-avb)
image_sha=$(sha256sum < "$image")
jq -n --arg ota_sha256 "$ota" --arg stock_system_ext_sha256 "$stock_sha" \
    --arg system_ext_sha256 "${image_sha%% *}" --arg system_ext_verity_root_digest "$(<system_ext.digest)" \
    --arg apk_sha256 "$updater_sha" --arg apk_path "/system_ext$apk" '
    {schema_version:1, artifact_kind:"axionos-p3-ota-isolated-system-ext",
     activation:"remove-stock-updater", $ota_sha256, $stock_system_ext_sha256, $system_ext_sha256,
     $system_ext_verity_root_digest, removed_updater:{package:"org.lineageos.updater", $apk_path, $apk_sha256}}
' > result/p3-ota-isolation.json
(cd result && sha256sum system_ext.img p3-ota-isolation.json > SHA256SUMS)
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

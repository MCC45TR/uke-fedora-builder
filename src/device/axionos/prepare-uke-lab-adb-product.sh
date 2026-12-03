#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare a private, keys-only AxionOS product image for a disposable lab install.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077
[[ $# == 5 ]] || {
    printf 'Usage: %s STOCK_PRODUCT_IMAGE OWNER_ADB_PUBKEY OWNER_ADB_PUBKEY_SHA256 VERITYSETUP NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
[[ -f $1 && ! -L $1 && -f $2 && ! -L $2 && $3 =~ ^[0-9a-f]{64}$ ]] || {
    printf 'Supply a regular stock product image and an explicitly pinned public key file.\n' >&2
    exit 64
}
stock=$(realpath -e -- "$1")
public_key=$(realpath -e -- "$2")
input_key_sha=$3
verity=$(realpath -e -- "$4")
output=$(realpath -m -- "$5")
[[ -f $verity && -x $verity && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/lab-adb-product-lock.json
ota=$(jq -er '.ota_sha256' "$profile/logical-images.json")
stock_sha=$(jq -er --arg ota "$ota" '
    select(.schema_version == 1 and .ota_sha256 == $ota) |
    .stock_product_sha256 | select(test("^[0-9a-f]{64}$"))
' "$lock")
epoch=$(jq -er '.filesystem_epoch' "$profile/logical-images.json")
[[ $epoch =~ ^[0-9]{1,10}$ ]]
work=$(mktemp -d -- "${output%/*}/.axion-lab-adb-product.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd "$work"

# ADB's public key is one 524-byte record encoded in Base64. Strip the
# optional host comment and leave the public key's RSA bytes unchanged.
head -c 959 -- "$public_key" > key-input
if [[ $(stat -c %s key-input) -gt 958 ]]; then
    printf 'Expected exactly one public key in Android ADB format.\n' >&2
    exit 1
fi
if ! printf '%s  key-input\n' "$input_key_sha" | sha256sum --check --strict --status; then
    printf 'Owner public key digest mismatch.\n' >&2
    exit 1
fi
if [[ $(awk 'END { print NR }' key-input) != 1 ]] ||
    ! grep -aExq '[A-Za-z0-9+/]{699}=( [ -~]{1,256})?' key-input; then
    printf 'Expected exactly one public key in Android ADB format.\n' >&2
    exit 1
fi
key=$(cut -d ' ' -f 1 key-input)
printf '%s' "$key" | base64 --decode > rsa-public
if [[ $(stat -c %s rsa-public) != 524 || $(base64 -w0 rsa-public) != "$key" ]]; then
    printf 'Expected a canonical Base64 Android ADB public key.\n' >&2
    exit 1
fi
read -r words < <(od -An -t u4 --endian=little -N4 rsa-public)
read -r low < <(od -An -t u1 -j8 -N1 rsa-public)
read -r high < <(od -An -t u1 -j263 -N1 rsa-public)
read -r exponent < <(od -An -t u4 --endian=little -j520 -N4 rsa-public)
if (( words != 64 || (low & 1) == 0 || high < 128 || exponent != 65537 )); then
    printf 'The ADB key must contain an RSA-2048 public modulus and exponent 65537.\n' >&2
    exit 1
fi
printf '%s\n' "$key" > adb_keys
key_sha=$(sha256sum < adb_keys)

mkdir result
image=result/product.img
cp --reflink=auto --sparse=always -- "$stock" "$image"
if ! printf '%s  %s\n' "$stock_sha" "$image" | sha256sum --check --strict --status; then
    printf 'Stock AxionOS product image digest mismatch.\n' >&2
    exit 1
fi
chmod 0600 "$image"
avbtool info_image --image "$image" > stock-avb
printf 'u:object_r:system_file:s0\0' > directory.context
printf 'u:object_r:adb_keys_file:s0\0' > adb_keys.context
debugfs -R 'dump /etc/build.prop stock-build.prop' "$image" 2> debugfs.log
[[ -s stock-build.prop ]]
{
    printf 'set_current_time @%s\n' "$epoch"
    cat <<'DEBUGFS'
mkdir /etc/security
ea_set -f directory.context /etc/security security.selinux
set_inode_field /etc/security uid 0
set_inode_field /etc/security gid 0
set_inode_field /etc/security mode 040755
write adb_keys /etc/security/adb_keys
ea_set -f adb_keys.context /etc/security/adb_keys security.selinux
set_inode_field /etc/security/adb_keys uid 0
set_inode_field /etc/security/adb_keys gid 0
set_inode_field /etc/security/adb_keys mode 0100644
DEBUGFS
} > edit.debugfs
debugfs -w -f edit.debugfs "$image" >> debugfs.log 2>&1
debugfs -R 'dump /etc/build.prop build.prop' "$image" 2>> debugfs.log
cmp stock-build.prop build.prop
debugfs -R 'dump /etc/security/adb_keys staged-key' "$image" 2>> debugfs.log
cmp adb_keys staged-key
debugfs -R 'stat /etc/security' "$image" > directory.stat 2>> debugfs.log
debugfs -R 'stat /etc/security/adb_keys' "$image" > key.stat 2>> debugfs.log
grep -Eq 'Type: directory +Mode: +0755 ' directory.stat
grep -Eq 'Type: regular +Mode: +0644 ' key.stat
grep -Eq 'User: +0 +Group: +0 ' directory.stat
grep -Eq 'User: +0 +Group: +0 ' key.stat
debugfs -R 'ea_get -f staged-directory.context /etc/security security.selinux' "$image" 2>> debugfs.log
debugfs -R 'ea_get -f staged-key.context /etc/security/adb_keys security.selinux' "$image" 2>> debugfs.log
cmp directory.context staged-directory.context
cmp adb_keys.context staged-key.context
e2fsck -fn "$image"

source "$here/refresh-uke-axion-verity.sh"
refresh_verity "$image" product
avbtool info_image --image "$image" > product-avb
cmp <(sed '/^ *Root Digest:/d' stock-avb) <(sed '/^ *Root Digest:/d' product-avb)
product_sha=$(sha256sum < "$image")
jq -n --arg ota_sha256 "$ota" --arg stock_product_sha256 "$stock_sha" \
    --arg product_sha256 "${product_sha%% *}" --arg product_verity_root_digest "$(<product.digest)" \
    --arg owner_public_key_sha256 "${key_sha%% *}" --arg owner_public_key_input_sha256 "$input_key_sha" '
    {schema_version:1, artifact_kind:"axionos-lab-adb-product", activation:"keys-only",
     usb_enabled_by_companion:false, $ota_sha256, $stock_product_sha256, $product_sha256,
     $product_verity_root_digest, $owner_public_key_sha256, $owner_public_key_input_sha256}
' > result/lab-adb-product.json
(cd result && sha256sum product.img lab-adb-product.json > SHA256SUMS)
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

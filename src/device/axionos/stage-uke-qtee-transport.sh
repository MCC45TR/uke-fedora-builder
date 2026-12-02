#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the verified KeyMint and Gatekeeper transport inputs for AxionOS Uke.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 4 ]] || {
    printf 'Usage: %s AXION_VENDOR_TREE QTEE_RPM COPR_TRUST_DB NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
stock=$(realpath -e -- "$1")
rpm=$(realpath -e -- "$2")
trust=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
[[ -d $stock && -f $rpm && -d $trust && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
lock=$here/uke-2.9-20261123/qtee-lock.json
work=$(mktemp -d -- "${output%/*}/.axion-uke-qtee.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT

expected_rpm=$(jq -er '.transport_rpm_sha256' "$lock")
printf '%s  %s\n' "$expected_rpm" "$rpm" | sha256sum --check --strict --status
rpmkeys --dbpath "$trust" --checksig "$rpm"
jq -er '.vendor_files | to_entries[] | [.key,.value] | @tsv' "$lock" > "$work/vendor-inputs"
while IFS=$'\t' read -r path digest; do
    [[ -f $stock/$path && $(realpath -e -- "$stock/$path") == "$stock/$path" ]]
    printf '%s  %s\n' "$digest" "$stock/$path" | sha256sum --check --strict --status
done < "$work/vendor-inputs"

artifact=usr/share/uke-gbos-qtee-android
libraries=(libukeqtee-client.so libminkadaptor.so libqcomtee.so)
mkdir "$work/native"
(
    cd "$work/native"
    items=()
    for library in "${libraries[@]}"; do items+=("./$artifact/$library"); done
    rpm2cpio "$rpm" | cpio -id --quiet "${items[@]}"
)
native=$work/native/$artifact
for library in "${libraries[@]}"; do
    [[ -f $native/$library && ! -L $native/$library ]]
done

consumer=libkeymasterdeviceutils.so
consumer_hash=$(jq -er --arg path "lib64/$consumer" '.vendor_files[$path]' "$lock")
bash "$here/../googlebookos/keymint/stage-qtee-client.sh" \
    "$stock/lib64/$consumer" "$consumer_hash" "$native/libukeqtee-client.so" "$work/client"

# Both shipped services retain their stock Keymaster helper imports.
symbols='^_ZN(14keymasterutils14KeymasterUtils|15keymasterdevice15KeymasterBuffer)'
readelf --dyn-syms --wide "$work/client/$consumer" |
    awk -v names="$symbols" '
        $7 ~ /^[0-9]+$/ && ($5 == "GLOBAL" || $5 == "WEAK") && $6 == "DEFAULT" && $8 ~ names {print $8}
    ' |
    sort -u > "$work/exports"
for dependency in lib64/libqtikeymint.so lib64/hw/libqtigatekeeper.so; do
    readelf --dyn-syms --wide "$stock/$dependency" |
        awk -v names="$symbols" '$7 == "UND" && $8 ~ names {print $8}' |
        sort -u > "$work/imports"
    [[ -s $work/imports ]]
    comm -23 "$work/imports" "$work/exports" > "$work/missing"
    if [[ -s $work/missing ]]; then
        printf 'Unresolved Keymaster imports for %s\n' "$dependency" >&2
        cat "$work/missing" >&2
        exit 1
    fi
done

result=$work/result
mkdir -p "$result/vendor/lib64"
install -m644 "$work/client/$consumer" "$result/vendor/lib64/"
for library in "${libraries[@]}"; do install -m644 "$native/$library" "$result/vendor/lib64/"; done
(cd "$result"; sha256sum vendor/lib64/*.so > SHA256SUMS)
jq -e '{schema_version, ota_sha256, transport_rpm_sha256, vendor_files}' "$lock" > "$result/qtee-provenance.json"
mv -T --no-clobber "$result" "$output"
[[ ! -e $result ]]

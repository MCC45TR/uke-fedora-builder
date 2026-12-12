#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the verified KeyMint and Gatekeeper transport inputs for AxionOS Uke.
set -Eeuo pipefail
export LC_ALL=C
umask 077
here=$(cd -- "$(dirname -- "$0")" && pwd)
source "$here/select-uke-profile.sh"
[[ $# == 4 ]] || {
    printf 'Usage: %s [--gms] AXION_VENDOR_TREE QTEE_RPM COPR_TRUST_DB NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
stock=$(realpath -e -- "$1")
rpm=$(realpath -e -- "$2")
trust=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
[[ -d $stock && -f $rpm && -d $trust && ! -e $output && ! -L $output ]]
lock=$profile/qtee-lock.json
work=$(mktemp -d -- "${output%/*}/.axion-uke-qtee.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT

cp --reflink=auto -- "$rpm" "$work/transport.rpm"
rpm=$work/transport.rpm
expected_rpm=$(jq -er '.transport_rpm_sha256' "$lock")
printf '%s  %s\n' "$expected_rpm" "$rpm" | sha256sum --check --strict --status
rpmkeys --dbpath "$trust" -Kv "$rpm" > "$work/signatures"
key=2204a661ea630a5303500085538797e72a3e4eca
if grep -Eq 'NOKEY|BAD|NOT OK' "$work/signatures"; then exit 1; fi
for kind in Header Legacy; do
    grep -Eq "^[[:space:]]+$kind OpenPGP .+ signature, key fingerprint: $key: OK$" "$work/signatures"
done
jq -er '.vendor_files | to_entries[] | [.key,.value] | @tsv' "$lock" > "$work/vendor-inputs"
while IFS=$'\t' read -r path digest; do
    [[ -f $stock/$path && $(realpath -e -- "$stock/$path") == "$stock/$path" ]]
    printf '%s  %s\n' "$digest" "$stock/$path" | sha256sum --check --strict --status
done < "$work/vendor-inputs"
jq -er '.listener_files | to_entries[] | [.value,.key] | join("  ")' "$lock" > "$work/listener-inputs"
bash "$here/../googlebookos/keymint/stage-qtee-listeners.sh" \
    "$stock/lib64" "$work/listener-inputs" "$work/listeners"

artifact=usr/share/uke-gbos-qtee-android
libraries=(libukeqtee-client.so libminkadaptor.so libqcomtee.so)
artifacts=("${libraries[@]}" uke-qtee-listenerd)
mkdir "$work/native"
(
    cd "$work/native"
    items=()
    for file in "${artifacts[@]}"; do items+=("./$artifact/$file"); done
    rpm2cpio "$rpm" | cpio -id --quiet "${items[@]}"
)
native=$work/native/$artifact
for file in "${artifacts[@]}"; do
    [[ -f $native/$file && ! -L $native/$file ]]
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
mkdir -p "$result/vendor/"{bin,etc/init,lib64}
install -m644 "$work/client/$consumer" "$result/vendor/lib64/"
for library in "${libraries[@]}"; do install -m644 "$native/$library" "$result/vendor/lib64/"; done
# Retain the qseecomd service, its file label, and its early-init ordering.
install -m755 "$native/uke-qtee-listenerd" "$result/vendor/bin/qseecomd"
for service in 'vendor.keymint-qti android.hardware.security.keymint-service-qti' \
               'vendor.gatekeeper_default android.hardware.gatekeeper-service-qti'; do
    read -r name program <<< "$service"
    path=etc/init/$program.rc
    awk -v service="service $name /vendor/bin/hw/$program" '
        { print }
        $0 == service { print "    setenv UKE_QTEE_REQUIRE_LISTENERS 1"; ++matched }
        END { exit matched != 1 }
    ' "$stock/$path" > "$result/vendor/$path"
    chmod 0644 "$result/vendor/$path"
done
(
    cd "$result"
    find vendor -type f -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
)
jq -e '{schema_version, transport_version, transport_rpm_sha256, vendor_files, listener_files} + (if .fastboot_sha256 then {profile_id, fastboot_sha256} else {ota_sha256} end)' \
    "$lock" > "$result/qtee-provenance.json"
mv -T --no-clobber "$result" "$output"
[[ ! -e $result ]]

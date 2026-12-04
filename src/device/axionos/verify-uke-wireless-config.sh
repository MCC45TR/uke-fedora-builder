#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Check the stock Wi-Fi service handoff to Android's native interface path.
set -Eeuo pipefail
export LC_ALL=C

[[ $# == 2 && ( $1 == stock || $1 == native ) && -d $2 && ! -L $2 ]] || {
    printf 'Usage: %s stock|native CONFIG_TREE\n' "${0##*/}" >&2
    exit 64
}
mode=$1
here=$(cd -- "$(dirname -- "$0")" && pwd)
lock=$here/uke-2.9-20261123/wireless-config-lock.json
cd -- "$2"
for part in vendor odm; do
    [[ -d $part/etc/init && -d $part/etc/vintf ]]
done

verify_files() {
    jq -er --arg group "$1" '.[$group] | to_entries[] | "\(.value)  \(.key)"' "$lock" |
        sha256sum --check --strict --quiet
}
verify_files preserve
if [[ $mode == stock ]]; then
    verify_files remove
else
    while IFS= read -r path; do
        if [[ -e $path || -L $path ]]; then
            printf 'Legacy Wi-Fi configuration remains at %s\n' "$path" >&2
            exit 1
        fi
    done < <(jq -er '.remove | keys[]' "$lock")
fi

legacy_pattern='android\.hardware\.wifi\.IWifi/default|vendor\.wifi_hal_legacy|/sys/kernel/icnss/(wlan_en_delay|wpss_boot)'
legacy_init=$(grep -rEl -- "$legacy_pattern" vendor/etc/init odm/etc/init || test "$?" -eq 1)
legacy_vintf=
shopt -s nullglob globstar
for file in {vendor,odm}/etc/vintf/**/*.xml {vendor,odm}/etc/manifest*.xml {vendor,odm}/manifest*.xml; do
    count=$(xmllint --nonet --xpath \
        'count(/manifest/hal[normalize-space(name)="android.hardware.wifi"])' "$file")
    if [[ $count != 0 ]]; then
        [[ $count == 1 && -z $legacy_vintf ]] || {
            printf 'Multiple vendor Wi-Fi HAL declarations in %s\n' "$file" >&2
            exit 1
        }
        legacy_vintf=$file
    fi
done

if [[ $mode == stock ]]; then
    expected_init=$(jq -er '.remove | keys[] | select(contains("/etc/init/"))' "$lock")
    expected_vintf=$(jq -er '.remove | keys[] | select(contains("/etc/vintf/"))' "$lock")
else
    expected_init=
    expected_vintf=
fi
if [[ $(sort <<< "$legacy_init") != "$expected_init" || $legacy_vintf != "$expected_vintf" ]]; then
    printf 'Unexpected Qualcomm Wi-Fi init or VINTF declarations in %s configuration\n' "$mode" >&2
    exit 1
fi

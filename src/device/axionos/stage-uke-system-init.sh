#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the source-built second-stage init for the pinned AxionOS system image.
set -Eeuo pipefail
export LC_ALL=C
umask 077
gms=false
if [[ ${1:-} == --december-gms ]]; then gms=true; shift; fi
[[ $# == 3 ]] || {
    printf 'Usage: %s [--december-gms] STOCK_SYSTEM_IMAGE INIT_BUILD_DIRECTORY NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
stock=$(realpath -e -- "$1")
build=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
[[ -f $stock && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/logical-images.json
if [[ $gms == true ]]; then
    lock=$here/uke-2.9-20261208-gms/system.json
    jq -e --arg source "$(sha256sum < "$profile/init-source.json" | cut -d" " -f1)" \
        --slurpfile pinned "$profile/init-source.json" \
        '.profile_id=="axionos-2.9-20261208-gms-uke" and .init_source_sha256==$source and
         .platform_manifest_sha256==$pinned[0].platform_manifest_sha256' "$lock" >/dev/null
fi
work=$(mktemp -d -- "${output%/*}/.axion-system-init.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT

for path in init init-build.json resolved-manifest.xml; do [[ -f $build/$path && ! -L $build/$path ]]; done
stock_image_sha=$(jq -er '.stock_system.image_sha256' "$lock")
stock_init_sha=$(jq -er '.stock_system.init_sha256' "$lock")
built_init_sha=$(jq -er --slurpfile source "$profile/init-source.json" '
    select(.schema_version == 1 and .target == "init_second_stage" and .source == $source[0] and
           .spoof_safetynet == false) |
    .init_sha256 | select(test("^[a-f0-9]{64}$"))
' "$build/init-build.json")
manifest_sha=$(jq -er '.platform_manifest_sha256 | select(test("^[a-f0-9]{64}$"))' "$profile/init-source.json")
jq -e --arg sha "$manifest_sha" '.resolved_manifest_sha256 == $sha' "$build/init-build.json" > /dev/null
printf '%s  %s\n' "$manifest_sha" "$build/resolved-manifest.xml" | sha256sum --check --strict --quiet
if [[ $built_init_sha == "$stock_init_sha" ]]; then
    printf 'AxionOS needs the rebuilt second-stage init before it can preserve bootloader state\n' >&2
    exit 1
fi
printf '%s  %s\n' "$stock_image_sha" "$stock" "$built_init_sha" "$build/init" | sha256sum --check --strict --quiet
if grep -aFq 'oplusboot.verifiedbootstate' "$build/init"; then
    printf 'The AxionOS replacement init still contains the stock boot-state override\n' >&2
    exit 1
fi
bash "$here/check-uke-system-init-abi.sh" "$stock" "$build/init" "$stock_init_sha"
result=$work/result
mkdir -p "$result/system/system/bin"
install -m755 "$build/init" "$result/system/system/bin/init"
printf '%s  %s\n' "$built_init_sha" "$result/system/system/bin/init" | sha256sum --check --strict --quiet
install -m644 "$build/init-build.json" "$result/"
mv -T --no-clobber "$result" "$output"
[[ ! -e $result ]]

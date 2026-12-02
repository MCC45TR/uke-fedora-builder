#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the pinned AxionOS init build defaults for shared boot.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 2 && -d $1 && ! -e $2 && ! -L $2 ]] || {
    printf 'Usage: %s AXION_SYSTEM_CORE NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
source_root=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/init-source.json
work=$(mktemp -d -- "${output%/*}/.axion-init-source.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -p -- "$work/result/init"

for file in init/Android.bp init/property_service.cpp; do
    [[ -f $source_root/$file && $(realpath -e -- "$source_root/$file") == "$source_root/$file" ]]
    hash=$(jq -er --arg file "$file" 'select(.schema_version == 1) | .source_sha256[$file]' "$lock")
    printf '%s  %s\n' "$hash" "$source_root/$file" | sha256sum --check --strict --quiet
    install -m644 -- "$source_root/$file" "$work/result/$file"
done
patch --batch --forward --fuzz=0 -d "$work/result" -p1 -i "$profile/init-preserve-boot-state.patch"
for file in init/Android.bp init/property_service.cpp; do
    hash=$(jq -er --arg file "$file" '.patched_sha256[$file]' "$lock")
    printf '%s  %s\n' "$hash" "$work/result/$file" | sha256sum --check --strict --quiet
done
install -m644 -- "$lock" "$work/result/init-source.json"
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -e $work/result ]]

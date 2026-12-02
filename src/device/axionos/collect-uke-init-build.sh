#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Bind the AxionOS ARM64 second-stage init output to its prepared source.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 4 ]] || {
    printf 'Usage: %s AXION_SYSTEM_CORE RESOLVED_MANIFEST BUILT_INIT NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
source_root=$(realpath -e -- "$1")
manifest=$(realpath -e -- "$2")
built_init=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
[[ -d $source_root && -f $manifest && -f $built_init && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/init-source.json
work=$(mktemp -d -- "${output%/*}/.axion-init-build.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
result=$work/result
mkdir -- "$result"

commit=$(jq -er '.commit' "$lock")
[[ $(git -C "$source_root" rev-parse --show-toplevel) == "$source_root" ]]
[[ $(git -C "$source_root" rev-parse HEAD) == "$commit" ]]
for file in init/Android.bp init/property_service.cpp; do
    hash=$(jq -er --arg file "$file" '.patched_sha256[$file]' "$lock")
    [[ $(realpath -e -- "$source_root/$file") == "$source_root/$file" ]]
    printf '%s  %s\n' "$hash" "$source_root/$file" | sha256sum --check --strict --quiet
done

install -m644 -- "$manifest" "$result/resolved-manifest.xml"
manifest=$result/resolved-manifest.xml
[[ $(xmllint --nonet --xpath 'count(/manifest/include)' "$manifest") == 0 ]]
[[ $(xmllint --nonet --xpath 'count(/manifest/project)' "$manifest") != 0 ]]
[[ $(xmllint --nonet --xpath 'count(/manifest/project[not(@revision) or string-length(@revision)!=40 or translate(@revision,"0123456789abcdef","")!=""])' "$manifest") == 0 ]]
overrides=$profile/init-build-projects.xml
mapfile -t projects < <(sed -nE 's/.*name="([A-Za-z0-9_]+)" path="([a-z/]+)" revision="([a-f0-9]{40})".*/\1 \2 \3/p' "$overrides")
[[ ${#projects[@]} -gt 0 && ${#projects[@]} == "$(xmllint --nonet --xpath 'count(/manifest/extend-project)' "$overrides")" ]]
for entry in "${projects[@]}"; do
    read -r name path revision <<< "$entry"
    project="/manifest/project[@name='$name'][@path='$path']"
    [[ $(xmllint --nonet --xpath "count($project)" "$manifest") == 1 ]]
    [[ $(xmllint --nonet --xpath "string($project/@revision)" "$manifest") == "$revision" ]]
done

install -m755 -- "$built_init" "$result/init"
readelf -hW "$result/init" > "$work/init.elf"
grep -Eq '^[[:space:]]*Machine:[[:space:]]+AArch64$' "$work/init.elf"
readelf -lW "$result/init" > "$work/init.segments"
grep -Fq '[Requesting program interpreter: /system/bin/bootstrap/linker64]' "$work/init.segments"
if grep -aFq 'oplusboot.verifiedbootstate' "$result/init"; then
    printf 'The AxionOS init build still contains the stock boot-state override\n' >&2
    exit 1
fi
init_hash=$(sha256sum < "$result/init")
manifest_hash=$(sha256sum < "$result/resolved-manifest.xml")
jq -n --slurpfile source "$lock" --arg init_sha256 "${init_hash%% *}" \
    --arg resolved_manifest_sha256 "${manifest_hash%% *}" '
    {schema_version:1,target:"init_second_stage",source:$source[0],spoof_safetynet:false,
     $init_sha256,$resolved_manifest_sha256}
' > "$result/init-build.json"
mv -T --no-clobber -- "$result" "$output"
[[ ! -e $result ]]

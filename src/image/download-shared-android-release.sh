#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Import the signed Android handoff by release ID and independent receipt digest.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }
digest() { sha256sum < "$1" | cut -d ' ' -f 1; }
[[ $# == 4 && $1 =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$ && $2 =~ ^[1-9][0-9]{0,13}$ &&
   $3 =~ ^[0-9a-f]{64}$ && ! -e $4 && ! -L $4 ]] ||
    fail 'Usage: download-shared-android-release.sh OWNER/REPO RELEASE_ID RECEIPT_SHA256 NEW_OUTPUT'
repository=$1
[[ ${repository#*/} != . && ${repository#*/} != .. ]] || fail 'Invalid producer repository.'
release=$2
pin=$3
output=$(realpath -m -- "$4")
work=$(mktemp -d -- "$output.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir "$work/result"
gh=(gh api --hostname github.com)
api=repos/$repository/releases
timeout 40 "${gh[@]}" "$api/$release" | head -c 1048577 > "$work/release.json"
(( $(stat -c %s "$work/release.json") <= 1048576 )) || fail 'The GitHub release record exceeds its limit.'
jq -ser --argjson release "$release" '
    def asset($name): [.assets[] | select(.name==$name)] |
        select(length==1) | .[0] |
        select(.state=="uploaded" and (.id|type=="number" and .==floor and .>0 and .<=99999999999999) and
          (.size|type=="number" and .==floor and .>0));
    select(length==1 and .[0].id==$release) | .[0] |
    (asset("axion-cohort.json") | select(.size<=32768)) as $receipt |
    (asset("boot.img") | select(.size==100663296)) as $boot |
    (asset("vbmeta.img") | select(.size>=256 and .size<=8192)) as $vbmeta |
    (asset("vbmeta_system.img") | select(.size>=256 and .size<=8192)) as $system |
    [$receipt,$boot,$vbmeta,$system] | select((map(.id)|unique|length)==4) |
    .[] | [.name,.id,.size] | @tsv
' "$work/release.json" > "$work/assets.tsv" || fail 'The release lacks a complete, unique Android boot handoff.'

while IFS=$'\t' read -r name asset size; do
    file=$work/result/$name
    timeout 180 "${gh[@]}" -H 'Accept: application/octet-stream' "$api/assets/$asset" |
        head -c "$((size+1))" > "$file"
    [[ $(stat -c %s "$file") == "$size" ]] || fail "The downloaded size differs for $name."
    if [[ $name == axion-cohort.json ]]; then
        [[ $(digest "$file") == "$pin" ]] || fail 'The Android receipt differs from its independent SHA-256.'
    else
        expected=$(jq -ser --arg name "$name" --argjson size "$size" '
            select(length==1 and .[0].image_bytes[$name]==$size) | .[0].images[$name] |
            select(type=="string" and test("^[0-9a-f]{64}$"))
        ' "$work/result/axion-cohort.json")
        [[ $(digest "$file") == "$expected" ]] || fail "The file $name differs from the verified Android receipt."
    fi
done < "$work/assets.tsv"
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -e $work/result ]] || fail 'The Android handoff destination already exists.'

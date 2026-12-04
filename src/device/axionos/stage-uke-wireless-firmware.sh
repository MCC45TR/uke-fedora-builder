#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Admit the WCN6750 firmware inputs for the pinned AxionOS product.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 4 ]] || {
    printf 'Usage: %s UKE_FIRMWARE_RPM WIRELESS_REGDB_RPM RPM_TRUST_DB NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
firmware_rpm=$(realpath -e -- "$1")
regdb_rpm=$(realpath -e -- "$2")
trust=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
[[ -f $firmware_rpm && -f $regdb_rpm && -d $trust && ! -e $4 && ! -L $4 ]]
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
lock=$here/uke-2.9-20261123/wireless-firmware-lock.json
jq -e '.schema_version == 1' "$lock" >/dev/null
work=$(mktemp -d -- "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd -- "$work"
mkdir -p result/firmware

admit_package() {
    local package=$1 rpm_path=$2 rpm_lock nevra digest key signatures path member mode size actual
    local -a members=()
    rpm_lock=$(jq -ec --arg package "$package" '
        .[$package] | select(.nevra | type == "string") |
        select((.sha256 | test("^[0-9a-f]{64}$")) and (.signing_fingerprint | test("^[0-9a-f]{40}$"))) |
        select((.files | type == "array" and length > 0 and length == (unique | length)))
    ' "$lock")
    IFS=$'\t' read -r nevra digest key < <(jq -er '[.nevra,.sha256,.signing_fingerprint] | @tsv' <<< "$rpm_lock")
    printf '%s  %s\n' "$digest" "$rpm_path" | sha256sum --check --strict --quiet
    signatures=$(rpmkeys --dbpath "$trust" -Kv "$rpm_path")
    grep -Eq "^[[:space:]]+Header OpenPGP .+ signature, key fingerprint: $key: OK$" <<< "$signatures"
    grep -Eq '^[[:space:]]+Payload SHA256 digest: OK$' <<< "$signatures"
    if grep -Eq 'NOKEY|BAD|NOT OK' <<< "$signatures"; then return 1; fi
    [[ $(rpm --dbpath "$trust" -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$rpm_path") == "$nevra" ]]
    [[ $(rpm --dbpath "$trust" -qp --qf '%{FILEDIGESTALGO}' "$rpm_path") == 8 ]]
    rpm --dbpath "$trust" -qp --qf '[%{FILENAMES}\t%{FILEMODES:perms}\t%{FILESIZES}\t%{FILEDIGESTS}\n]' "$rpm_path" > "$package.header"
    while IFS= read -r path; do
        [[ $path =~ ^(ath11k/WCN6750/hw1\.0/(board|regdb)\.bin|qca6750/wpss\.(mdt|b[0-9]{2})|regulatory\.db(\.p7s)?)$ ]]
        members+=("./usr/lib/firmware/$path")
    done < <(jq -er '.files[]' <<< "$rpm_lock")
    [[ ${#members[@]} == "$(jq -er '.files | length' <<< "$rpm_lock")" ]]
    mkdir -- "$package"
    (cd "$package"; rpm2cpio "$rpm_path" | cpio --extract --make-directories --quiet "${members[@]}")
    for member in "${members[@]}"; do
        path=${member#./usr/lib/firmware/}
        actual=$package/${member#./}
        IFS=$'\t' read -r mode size digest < <(
            awk -F '\t' -v path="${member#.}" '$1 == path { print $2 "\t" $3 "\t" $4; ++n } END { if (n != 1) exit 1 }' "$package.header"
        )
        [[ $mode == -rw-r--r-- && $size =~ ^[1-9][0-9]*$ && $digest =~ ^[0-9a-f]{64}$ ]]
        [[ -f $actual && ! -L $actual && $(stat -c %s -- "$actual") == "$size" && ! -e result/firmware/$path ]]
        printf '%s  %s\n' "$digest" "$actual" | sha256sum --check --strict --quiet
        install -D -m 0644 -- "$actual" "result/firmware/$path"
        printf '%s\t%s\t%s\t%s\n' "$path" "$package" "$size" "$digest"
    done
}

admit_package uke_firmware "$firmware_rpm" > firmware.tsv
admit_package wireless_regdb "$regdb_rpm" >> firmware.tsv
openssl cms -verify -binary -inform DER -in result/firmware/regulatory.db.p7s \
    -content result/firmware/regulatory.db -noverify -out /dev/null
sort -o firmware.tsv firmware.tsv
jq -n --rawfile inventory firmware.tsv --slurpfile lock "$lock" '
    {schema_version:1,
     packages:($lock[0] | del(.schema_version) | map_values(del(.files))),
     files:($inventory | rtrimstr("\n") | split("\n") | map(split("\t") |
         {path:.[0],package:.[1],bytes:(.[2]|tonumber),sha256:.[3]}))}
' > result/wireless-firmware.json
(cd result; find firmware -type f -print0 | sort -z | xargs -0 sha256sum --; sha256sum -- wireless-firmware.json) > result/SHA256SUMS
(cd result; sha256sum --check --strict --quiet SHA256SUMS)
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

if [[ $# != 3 || ! -d $1 || ! -f $2 || -e $3 || -L $3 ]]; then
    printf 'Usage: %s STOCK_VENDOR_LIB64 VERIFIED_SHA256SUMS NEW_OUTPUT_DIR\n' "${0##*/}" >&2
    exit 64
fi
stock=$(realpath -e -- "$1")
manifest=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
work=$(mktemp -d -- "${output%/*}/uke-qtee-listeners.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT

required=(
    'librpmb.so smci_dispatch rpmb_init_service'
    'libssd.so smci_dispatch ssd_init_service'
    'libgpt.so smci_dispatch gpt_init_service'
    'libdrmtime.so smci_dispatch'
    'libdrmfs.so smci_dispatch smci_gpdispatch config_path_init'
    'libGPreqcancel.so smci_dispatch smci_listener_init'
    'libGPreqcancel_svc.so'
    'libops.so smci_dispatch smci_listener_init'
    'libspl.so smci_dispatch smci_listener_init'
    'libqisl.so smci_dispatch smci_listener_init'
)

die() {
    printf '%s: %s\n' "${0##*/}" "$1" >&2
    exit 1
}

declare -A allowed hashes
for entry in "${required[@]}"; do
    allowed[${entry%% *}]=1
done

while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^([0-9a-f]{64})[[:blank:]]+[\*]?([A-Za-z0-9_.]+)$ ]] ||
        die 'Expected SHA-256 and a vendor library basename in the manifest'
    digest=${BASH_REMATCH[1]}
    lib=${BASH_REMATCH[2]}
    [[ ${allowed[$lib]:-} && ! ${hashes[$lib]:-} ]] ||
        die "Unexpected or duplicate manifest entry $lib"
    hashes[$lib]=$digest
done < "$manifest"

mkdir "$work/result"
for entry in "${required[@]}"; do
    read -r -a fields <<< "$entry"
    lib=${fields[0]}
    [[ ${hashes[$lib]:-} && -f $stock/$lib && ! -L $stock/$lib ]] ||
        die "Missing verified Uke library $lib"
    file=$work/result/$lib
    install -m644 -- "$stock/$lib" "$file"
    digest=$(sha256sum -- "$file")
    [[ ${digest%% *} == "${hashes[$lib]}" ]] || die "SHA-256 mismatch for $lib"

    readelf -h -- "$file" > "$work/header"
    readelf --notes --wide -- "$file" > "$work/notes"
    readelf --dynamic --wide -- "$file" > "$work/dynamic"
    readelf --dyn-syms --wide -- "$file" > "$work/symbols"
    grep -Eq '^  Machine: +AArch64$' "$work/header" &&
        grep -Eq '^  Type: +DYN' "$work/header" &&
        grep -Eq '^  Android[[:space:]]' "$work/notes" &&
        [[ $(awk -F'[][]' '/\(SONAME\)/ {print $2}' "$work/dynamic") == "$lib" ]] ||
        die "Unexpected Android ELF identity for $lib"
    if grep -Eq 'GLIBC_|libc\.so\.6|\(RPATH\)|\(RUNPATH\)' "$work/dynamic" "$work/symbols"; then
        die "Unexpected library search path or glibc reference in $lib"
    fi
    for symbol in "${fields[@]:1}"; do
        awk -v name="$symbol" '
            $4 == "FUNC" && ($5 == "GLOBAL" || $5 == "WEAK") &&
            $6 == "DEFAULT" && $7 ~ /^[0-9]+$/ && $8 == name { found = 1 }
            END { exit !found }
        ' "$work/symbols" || die "Missing listener export $symbol in $lib"
    done

    awk -F'[][]' -v lib="$lib" '/\(NEEDED\)/ {
        if ($2 !~ /^[A-Za-z0-9_.@+-]+\.so$/) exit 1
        print lib "\t" $2
    }' "$work/dynamic" >> "$work/result/NEEDED.tsv" || die "Unexpected dependency name in $lib"
    printf '%s  %s\n' "${hashes[$lib]}" "$lib" >> "$work/result/SHA256SUMS"
done

mv -nT -- "$work/result" "$output"
[[ ! -e $work/result ]]

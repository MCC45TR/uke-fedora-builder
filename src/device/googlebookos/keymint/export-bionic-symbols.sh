#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 022

[[ ( $# == 2 || $# == 3 ) && -d $1 && ! -e $2 && ! -L $2 ]] || {
    printf 'Usage: %s VERIFIED_BIONIC_LIB64 NEW_EXPORT_LIST_DIR [VERIFIED_VENDOR_LIBLOG]\n' "${0##*/}" >&2
    exit 64
}
runtime=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
work=$(mktemp -d -- "${output%/*}/bionic-exports.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir "$work/result"

libraries=(libc.so libm.so libdl.so)
if [[ $# == 3 ]]; then
    vendor_log=$(realpath -e -- "$3")
    libraries+=(liblog.so)
fi
for soname in "${libraries[@]}"; do
    source=$runtime/$soname
    if [[ $soname == liblog.so ]]; then
        source=$vendor_log
    fi
    readelf -h "$source" > "$work/header"
    grep -Eq '^  Machine: +AArch64$' "$work/header"
    grep -Eq '^  Type: +DYN' "$work/header"
    readelf --notes --wide "$source" > "$work/notes"
    grep -Eq '^  Android[[:space:]]' "$work/notes"
    [[ $(readelf -d "$source" | awk -F'[][]' '/\(SONAME\)/ {print $2}') == "$soname" ]]

    # GNU readelf can render an Android IFUNC type in several fields.
    # Find the binding and visibility columns independently of that type.
    readelf --dyn-syms --wide "$source" | awk '
        $1 ~ /^[0-9]+:$/ {
            for (i = 5; i <= NF - 3; i++) {
                if (($i != "GLOBAL" && $i != "WEAK") || $(i + 1) != "DEFAULT") continue
                if ($(i + 2) == "UND") break
                name = $(i + 3)
                if (index(name, "@") && !index(name, "@@")) break
                sub(/@@.*/, "", name)
                if (name ~ /^[A-Za-z_][A-Za-z_0-9]*$/) print name
                break
            }
        }
    ' | sort -u > "$work/result/$soname"
    [[ -s $work/result/$soname ]]
done

mv -nT -- "$work/result" "$output"
[[ ! -e $work/result ]]

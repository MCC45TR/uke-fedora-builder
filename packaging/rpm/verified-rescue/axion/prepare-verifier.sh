#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Extend the installed unstable rescue verifier for typed AxionOS carriers.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 2 ]] || {
    printf 'Usage: %s SIGNED_PROVIDER_EXECUTABLE NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
input=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
[[ -f $input && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d "${output%/*}/.axion-rescue-verifier.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
install -m755 -- "$input" "$work/verified-rescue.sh"
printf '%s  %s\n' '212e88bc625233a13b615c90e35b24cc26b69105740a15f6ca9201dd492d3908' \
    "$work/verified-rescue.sh" | sha256sum --check --strict --quiet
patch --batch --forward --fuzz=0 -d "$work" -p1 -i "$here/verified-rescue-axion-b.patch"
bash -n "$work/verified-rescue.sh"
mv -T --no-clobber -- "$work/verified-rescue.sh" "$output"
[[ ! -e $work/verified-rescue.sh ]]

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Run with a verified core and stock December partitions on the host only.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 5 ]] || { echo "Usage: $0 STOCK CORE VERIFIED_AUDIT AUDIT_SHA256 VERITYSETUP" >&2; exit 2; }
here=$(realpath -e -- "$(dirname -- "$0")/../src/device/axionos")
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
mkdir "$work/stock" "$work/audit" "$work/producer"
cp -r -- "$here/uke-2.9-20261208-gms" "$work/producer"
cp -- "$here"/{prepare-uke-gms-dlkm.sh,write-uke-gms-dlkm.sh,refresh-uke-axion-verity.sh,boot-module-identity.jq} "$work/producer/"
run() { bash "$work/producer/prepare-uke-gms-dlkm.sh" "$@"; }
reject() {
    local expected=$1
    shift
    if run "$@" > "$work/log" 2>&1; then echo "Unexpected acceptance at $expected" >&2; exit 1; fi
    grep -Fxq "Axion GMS DLKM failed at $expected" "$work/log" || { tail -5 "$work/log" >&2; exit 1; }
}
run --check-only "$@" > "$work/first"
run --check-only "$@" > "$work/second"
cmp -s "$work/first" "$work/second"
head -n 2 "$work/first" | jq -se '
    length==2 and .[0]["system_dlkm.img"].module_count==10 and .[1]["vendor_dlkm.img"].module_count==19 and
    all(.[][]; all(.sha256,.verity_root_digest,.modules_sha256,.modules_load_sha256; test("^[a-f0-9]{64}$")))
' >/dev/null
reject output "$@" "$work"
reject stock --check-only "$work/stock" "${@:2}"
reject core --check-only "$1" "$3/audit.json" "${@:3}"
cp -- "$3"/{audit.json,modules.tsv} "$work/audit/"
printf 'x\n' >> "$work/audit/modules.tsv"
reject audit --check-only "$1" "$2" "$work/audit" "$4" "$5"
profile=$work/producer/uke-2.9-20261208-gms/late-modules.json
jq '.vendor_dlkm.modules |= map(select(. != "msm"))' "$profile" > "$work/changed"
cp "$work/changed" "$profile"
reject dependency --check-only "$@"
jq '.system_dlkm.modules |= reverse' "$here/uke-2.9-20261208-gms/late-modules.json" > "$profile"
reject dependency --check-only "$@"
printf '%s\n' 'Reproduced both module images and refused six invalid inputs.'

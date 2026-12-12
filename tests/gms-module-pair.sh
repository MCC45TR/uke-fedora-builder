#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Metadata-only regression tests. Neither private keys nor a device are used.
set -Eeuo pipefail
export LC_ALL=C
umask 077
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
cd "$work"
lock=$repo/src/device/axionos/uke-2.9-20261208-gms/late-modules.json
sha=$(sha256sum < "$lock" | cut -d ' ' -f1)
jq --arg sha "$sha" '
    def fixture($n): {sha256:($n*64),modules_sha256:("1"*64),modules_load_sha256:("2"*64),
        verity_root_digest:("3"*64),module_count:(.modules|length)};

    {schema_version:1,activation:"staged",profile_id,fastboot_sha256,profile_sha256:$sha,
     release_id:"7.3.8-1-unstable",core_sha256:("4"*64),boot_sha256:("5"*64),
     module_certificate_sha256:("6"*64),module_inventory_sha256:("7"*64),audit_sha256:("8"*64),
     images:{"system_dlkm.img":(.system_dlkm|fixture("a")),"vendor_dlkm.img":(.vendor_dlkm|fixture("b"))}}
' "$lock" > good
jq '{pins:{profile_id,fastboot_sha256,core_sha256},image:{core_sha256,module_inventory_sha256}}' good > pair
jq '{release_id,boot:{boot_sha256},module_certificate_sha256,module_inventory_sha256,
    android_bootstrap:{module_certificate_sha256,module_inventory_sha256,first_stage_module_names:["system_heap"]}}' good > manifest
jq --slurpfile late "$lock" '.images|with_entries(.value={sha256:.value.sha256,
    bytes:$late[0][.key|sub("[.]img$";"")].bytes})' good > images
jq '.images | with_entries(.key|=sub("[.]img$";"") | .value=.value.verity_root_digest)' good > roots
check() {
    jq -se --slurpfile pair pair --slurpfile kernel manifest --slurpfile late "$lock" --slurpfile images images \
        --slurpfile roots roots --arg profile_sha "$sha" -f "$repo/src/image/verify-axion-gms-dlkm.jq" record >/dev/null
}
cp good record
check
reject() {
    local file=$1 filter=$2
    jq "$filter" "$file" > bad
    mv "$file" backup
    mv bad "$file"
    if check; then echo "Unexpected acceptance of $filter" >&2; exit 1; fi
    mv backup "$file"
}
reject record '.core_sha256=("f"*64)'
reject record '.boot_sha256=("f"*64)'
reject record '.module_certificate_sha256=("f"*64)'
reject record '.module_inventory_sha256=("f"*64)'
reject record '.release_id="7.3.8-2-unstable"'
reject record '.profile_sha256=("f"*64)'
reject record '.profile_id="axionos-2.9-20261123-uke"'
reject record '.images["system_dlkm.img"].module_count=60'
reject record '.images["vendor_dlkm.img"].sha256=("f"*64)'
reject record 'del(.images["system_dlkm.img"])'
reject record '.images["vendor_dlkm.img"].modules_sha256=null'
reject roots '.system_dlkm=("9"*64)'
reject roots 'del(.vendor_dlkm)'
reject images '.["system_dlkm.img"].bytes+=1'
reject manifest '.android_bootstrap.first_stage_module_names+=["nt36532_uke_touch"]'
reject pair '.image.core_sha256=("e"*64)'
check
echo 'Verified one module pair and rejected 16 inconsistent records.'

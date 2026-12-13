#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Fixture-only trust pins and observed extents. This never opens a block device.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 1 && -x $1 ]]
tool=$(realpath -e -- "$1")
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
source "$repo/src/image/rescue-verity-layout.sh"
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
cd "$work"

id=11111111111111111111111111111111
release=7.3.7-8-unstable
commit=6a0174c48bfc0d1e772f5b8dde7d207133b573be
hash=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
super=11274289152
start=14897152
bytes=2255486976
sectors=$((bytes / 512))
layout=$(rescue_verity_layout "$bytes")
jq -n --arg id "$id" --arg release "$release" --arg commit "$commit" --arg hash "$hash" \
    --argjson super "$super" --argjson start "$start" --argjson sectors "$sectors" --argjson inner "$layout" '
    {schema_version:1,platform:"xiaomi,uke",cohort_id:$id,kernel_release:$release,kernel_source_commit:$commit,
     layout:"axion-uke-rescue-v1",logical_partition:"fedora_rescue",logical_group:"senemos_recovery",
     super_bytes:$super,logical_block_bytes:4096,rescue_start_sector:$start,rescue_sectors:$sectors,
     verity:{data_blocks:$inner.data_blocks,hash_start_blocks:$inner.data_blocks,hash_blocks:$inner.hash_blocks,
              root_sha256:$hash,salt:$hash,container_sha256:$hash}}' > valid.json
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out key.pem 2> keygen.log
openssl pkey -in key.pem -pubout -out key.pub
pin=$(openssl pkey -pubin -in key.pub -outform DER | sha256sum | cut -d ' ' -f1)
context=("$id" "$release" "$commit" "$super" 4096 "$start" "$sectors")
sign() {
    { printf '%s\n' "${2:-UKE-AXION-RESCUE-v1}"; cat "$1"; } > signed
    openssl dgst -sha256 -sign key.pem -sigopt rsa_padding_mode:pss \
        -sigopt rsa_pss_saltlen:32 -sigopt rsa_mgf1_md:sha256 -out signature signed
}
run() { timeout 5s "$tool" --axion-rescue key.pub "$pin" signed signature "$@"; }
reject() {
    local status=0
    run "$@" > refusal.json 2> refusal.log || status=$?
    [[ $status == 1 && ! -s refusal.json ]]
    grep -Fxq UKE_COHORT_MANIFEST_REJECTED refusal.log
}

sign valid.json
run "${context[@]}" |
    jq -e --arg root "$hash" --argjson start "$start" --argjson sectors "$sectors" '
    .signature_verified and .extent_matched and (.mapping_created|not) and
    .start_sector==$start and .sectors==$sectors and .data_blocks==546352 and
    .hash_start_blocks==546352 and .hash_blocks==4304 and .root_sha256==$root' >/dev/null

while IFS= read -r change; do
    jq "$change" valid.json > changed.json
    sign changed.json
    reject "${context[@]}"
done <<'MUTATIONS'
.schema_version=2
.platform="other,device"
.layout="seed4-v1"
.logical_partition="system_b"
.logical_group="xiaomi_dynamic_partitions_b"
.cohort_id="22222222222222222222222222222222"
.kernel_source_commit="1111111111111111111111111111111111111111"
.rescue_start_sector+=2048
.rescue_sectors-=8
.verity.hash_start_blocks-=1
.verity.hash_blocks+=1
.verity.ignore_corruption=true
.userdata_seed={bytes:4096}
MUTATIONS

sign valid.json UKE-PROTECTED-COHORT-v1
reject "${context[@]}"
sed 's/"schema_version": 1/"schema_version": 1, "schema_version": 1/' valid.json > changed.json
sign changed.json
reject "${context[@]}"
sign valid.json
reject "$id" "$release" "$commit" "$super" 512 "$start" "$sectors"
reject "$id" "$release" "$commit" "$super" 4096 "$((start + 2048))" "$sectors"
jq '.verity.root_sha256="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' valid.json > changed.json
{ printf 'UKE-AXION-RESCUE-v1\n'; cat changed.json; } > signed
reject "${context[@]}"

echo 'AxionOS rescue signature, immutable context, dedicated extent and verity bounds passed'

jq 'del(.logical_partition,.logical_group,.super_bytes,.logical_block_bytes,.rescue_start_sector)
    | .layout="fedora-standalone-usb-rescue-v1" | .container_bytes=(.rescue_sectors*512)
    | del(.rescue_sectors)' valid.json > usb.json
usb_domain=UKE-FEDORA-USB-RESCUE-v1
usb_context=("$id" "$release" "$commit" "$bytes")
usb_run() { timeout 5s "$tool" --fedora-usb-rescue key.pub "$pin" signed signature "$@"; }
usb_reject() {
    local status=0
    usb_run "$@" > refusal.json 2> refusal.log || status=$?
    [[ $status == 1 && ! -s refusal.json ]]
    grep -Fxq UKE_COHORT_MANIFEST_REJECTED refusal.log
}
sign usb.json "$usb_domain"
usb_run "${usb_context[@]}" | jq -e --argjson bytes "$bytes" --arg digest "$hash" '
    .signature_verified and (.mapping_created|not) and
    .container_bytes==$bytes and .container_sha256==$digest' >/dev/null
usb_reject "$id" "$release" "$commit" "$((bytes - 4096))"
usb_reject "$id" "7.3.7-9-unstable" "$commit" "$bytes"
sign usb.json UKE-FEDORA-RESCUE-v1
usb_reject "${usb_context[@]}"
for change in '.logical_partition="fedora_rescue"' '.container_bytes+=1' \
              '.verity.hash_blocks+=1' '.verity.container_sha256="invalid"'; do
    jq "$change" usb.json > changed.json
    sign changed.json "$usb_domain"
    usb_reject "${usb_context[@]}"
done
echo 'Removable rescue signature, exact container length, geometry and domain separation passed'

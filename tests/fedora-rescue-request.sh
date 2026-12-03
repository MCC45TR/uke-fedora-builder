#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Exercise the entry producer's approved request binding without signing.
set -Eeuo pipefail
export LC_ALL=C
umask 077
repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
# shellcheck source=src/image/fedora-rescue-request.sh
source "$repo/src/image/fedora-rescue-request.sh"
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
refused=0

digest() { sha256sum < "$1" | cut -d ' ' -f 1; }
reject() {
    if "$@" > "$work/rejected.stdout" 2> "$work/rejected.stderr"; then
        printf 'Unexpected approval in %s\n' "$1" >&2
        exit 1
    fi
    [[ ! -s $work/rejected.stdout ]]
    refused=$((refused + 1))
}

carrier=$work/carrier.raw
signed=$work/manifest.bytes
request=$work/signing-request.json
test_signer=$(printf '%064x' 1)
foreign_signer=$(printf '%064x' 2)
root=$(printf '%064x' 3)
salt=$(printf '%064x' 4)

truncate -s "$((1048576 + 4096))" "$carrier"
printf 'rescue fixture bytes\n' | dd of="$carrier" bs=1 seek=1048576 conv=notrunc status=none
meta=$(dd if="$carrier" bs=1M count=1 status=none | sha256sum | cut -d ' ' -f 1)
content=$(dd if="$carrier" bs=4096 skip=256 count=1 status=none | sha256sum | cut -d ' ' -f 1)
{
    printf 'UKE-FEDORA-RESCUE-v1\n'
    jq -ncS --arg root "$root" --arg salt "$salt" --arg container "$content" \
        '{verity:{root_sha256:$root,salt:$salt,container_sha256:$container}}'
} > "$signed"
manifest=$(digest "$signed")
jq -n --arg manifest "$manifest" --arg meta "$meta" --arg pin "$test_signer" '
    {schema_version:1,artifact_kind:"unsigned-fedora-rescue-signing-input",
      manifest_sha256:$manifest,metadata_sha256:$meta,layout_reader_sha256:$pin,
      verity_report_sha256:$pin,composition_sha256:$pin,kernel_inputs_sha256:$pin,
      expected_signer_spki_sha256:$pin}
' > "$request"
request_pin=$(digest "$request")
bindings=$(read_approved_fedora_rescue_request "$request" "$request_pin" "$test_signer")
[[ $bindings == "$manifest"$'\t'"$meta" ]]
read -r approved_manifest approved_metadata <<< "$bindings"
fedora_rescue_matches_request "$carrier" "$signed" "$approved_manifest" "$approved_metadata"
fedora_rescue_matches_extent "$carrier" "$signed" 2048 8

reject read_approved_fedora_rescue_request "$request" "$foreign_signer" "$test_signer"
reject read_approved_fedora_rescue_request "$request" "$request_pin" "$foreign_signer"
for field in expected_signer_spki_sha256 manifest_sha256 metadata_sha256; do
    jq --arg field "$field" '.[$field] = null' "$request" > "$work/invalid.json"
    reject read_approved_fedora_rescue_request "$work/invalid.json" "$(digest "$work/invalid.json")" "$test_signer"
done
cat "$request" "$request" > "$work/multiple.json"
reject read_approved_fedora_rescue_request "$work/multiple.json" "$(digest "$work/multiple.json")" "$test_signer"
ln -s "$request" "$work/request-link"
reject read_approved_fedora_rescue_request "$work/request-link" "$request_pin" "$test_signer"

for field in root_sha256 salt; do
    {
        printf 'UKE-FEDORA-RESCUE-v1\n'
        tail -n +2 "$signed" | jq -cS --arg field "$field" --arg other "$foreign_signer" \
            '.verity[$field] = $other'
    } > "$work/substitute.bytes"
    fedora_rescue_matches_extent "$carrier" "$work/substitute.bytes" 2048 8
    reject fedora_rescue_matches_request "$carrier" "$work/substitute.bytes" "$approved_manifest" "$approved_metadata"
done

cp --sparse=always "$carrier" "$work/changed-metadata.raw"
printf 'M' | dd of="$work/changed-metadata.raw" bs=1 seek=12288 conv=notrunc status=none
fedora_rescue_matches_extent "$work/changed-metadata.raw" "$signed" 2048 8
reject fedora_rescue_matches_request "$work/changed-metadata.raw" "$signed" "$approved_manifest" "$approved_metadata"
cp --sparse=always "$carrier" "$work/changed-extent.raw"
printf 'R' | dd of="$work/changed-extent.raw" bs=1 seek=1048577 conv=notrunc status=none
fedora_rescue_matches_request "$work/changed-extent.raw" "$signed" "$approved_manifest" "$approved_metadata"
reject fedora_rescue_matches_extent "$work/changed-extent.raw" "$signed" 2048 8
reject fedora_rescue_matches_extent "$carrier" "$signed" 2048 9
reject fedora_rescue_matches_extent "$carrier" "$signed" '2048+0' 8

[[ $refused == 13 ]]
printf 'Approved request, manifest, metadata and rescue extent checked. %s refusals passed.\n' "$refused"

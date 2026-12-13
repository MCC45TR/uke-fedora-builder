#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Bind the standalone Fedora entry producer to its approved author request.

read_approved_fedora_rescue_request() {
    local request=$1 expected=$2 signer=$3 actual
    [[ -f $request && ! -L $request && $(stat -c %s -- "$request") -le 65536 &&
        $expected =~ ^[a-f0-9]{64}$ && $signer =~ ^[a-f0-9]{64}$ &&
        $expected =~ [1-9a-f] && $signer =~ [1-9a-f] ]] || return 1
    actual=$(sha256sum < "$request") || return
    [[ ${actual%% *} == "$expected" ]] || return 1
    jq -ers --arg signer "$signer" '
        select(length == 1) | .[0] |
        select(.schema_version == 1 and .artifact_kind == "unsigned-fedora-rescue-signing-input" and
            .expected_signer_spki_sha256 == $signer and
            ([.manifest_sha256, .metadata_sha256, .layout_reader_sha256, .verity_report_sha256,
              .composition_sha256, .kernel_inputs_sha256] |
                all(.[]; type == "string" and test("^[0-9a-f]{64}$") and test("[1-9a-f]")))) |
        [.manifest_sha256, .metadata_sha256] | @tsv
    ' "$request"
}

fedora_rescue_matches_request() {
    local carrier=$1 manifest=$2 manifest_sha=$3 metadata_sha=$4 actual_manifest actual_metadata
    [[ -f $manifest && ! -L $manifest && $(stat -c %s -- "$manifest") -le 65536 ]] || return 1
    actual_manifest=$(sha256sum < "$manifest") || return
    [[ ${actual_manifest%% *} == "$manifest_sha" ]] || return 1
    actual_metadata=$(dd if="$carrier" bs=1M count=1 iflag=fullblock status=none | sha256sum) || return
    [[ ${actual_metadata%% *} == "$metadata_sha" ]]
}

fedora_rescue_matches_extent() {
    local carrier=$1 manifest=$2 start=$3 sectors=$4 expected actual size
    [[ $start =~ ^[1-9][0-9]{0,9}$ && $sectors =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    size=$(stat -c %s -- "$carrier") || return
    ((start >= 2048 && (start + sectors) * 512 <= size)) || return 1
    expected=$(tail -n +2 -- "$manifest" | jq -er '.verity.container_sha256') || return
    actual=$(dd if="$carrier" bs=1M iflag=skip_bytes,count_bytes,fullblock \
        skip="$((start * 512))" count="$((sectors * 512))" status=none | sha256sum) || return
    [[ ${actual%% *} == "$expected" ]]
}

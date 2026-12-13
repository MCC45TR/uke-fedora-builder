#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail

if (( $# != 2 )); then
    printf 'Usage: %s BEFORE.json AFTER.json\n' "${0##*/}" >&2
    exit 2
fi

jq --null-input --exit-status --slurpfile before "$1" --slurpfile after "$2" '
    def digest: type == "string" and test("^[0-9a-f]{64}$");
    def valid_report:
        type == "object" and .schema_version == 1 and
        .mode == "--read-disposable-inlinecrypt-record" and
        .result == "disposable-inlinecrypt-record-read-passed" and
        .source_partition == "dtbo_a" and .key_ioctl_attempts == 1 and
        .physical_ufs_topology_verified == true and .hardware_wrapped_keys_advertised == true and
        .raw_keys_advertised == false and .aes_256_xts_4096_advertised == true and
        .prepared_from_persistent_record == true and .disposable_hardware_key_generated == false and
        .temporary_read_only_mapping_used == true and .hardware_read_transformed == true and
        .volume_or_mapping_written == false and .owned_handles_released == true and
        (.boot_id | type == "string" and test("^[0-9a-f]{32}$")) and
        (.backing_sha256 | digest) and (.mapped_sha256 | digest) and
        .backing_sha256 != .mapped_sha256;

    if ($before | length) != 1 or ($after | length) != 1 then
        error("Each file must contain one report")
    elif any(($before[0], $after[0]); valid_report | not) then
        error("Incomplete HWKM read-only report")
    elif $before[0].boot_id == $after[0].boot_id then
        error("Reports are from the same kernel boot")
    elif $before[0].backing_sha256 != $after[0].backing_sha256 then
        error("The UFS test block changed")
    elif $before[0].mapped_sha256 != $after[0].mapped_sha256 then
        error("The ICE output changed")
    else
        {
            persistent_hwkm_read_reproduced_across_boots: true,
            physical_power_off_verified_by_tool: false,
            boot_identity_key_policy_proved: false
        }
    end
'

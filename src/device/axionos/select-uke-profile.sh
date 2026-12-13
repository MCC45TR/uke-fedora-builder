#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Sourced by the image producers. Only the named ROMs have reviewed inputs.
profile=$here/uke-2.9-20261123
profile_args=()
identity=.ota_sha256
if [[ ${1:-} == --gms ]]; then
    shift
    profile=$here/uke-2.9-20261208-gms
    profile_args=(--gms)
    identity=.fastboot_sha256
    jq -se '
        length==4 and all(.[]; .schema_version==1 and
          .profile_id=="axionos-2.9-20261208-gms-uke" and
          .fastboot_sha256=="2a521ffc838593889fc4eaa46e4e8a13a17d99402d60461dd308b06006cc116a" and
          (has("ota_sha256")|not)) and
        .[0].stock_system==.[1].stock_system
    ' "$profile"/{system,logical-images,qtee-lock,qtee-policy-lock}.json >/dev/null
fi

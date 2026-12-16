#!/usr/bin/env bash
# Fixed repository/key routes shared by kernel and root assembly.
# shellcheck disable=SC2034
public_channel() {
    local channel=$1 policy=$2 project fingerprint expected_project expected_fingerprint
    case $channel in
        stable) expected_project=uke-linux; expected_fingerprint=30DFB81A724CE0762F9DF77F844A293E5068FAFE;;
        dev) expected_project=uke-linux-dev; expected_fingerprint=67F63EFD4602A9FC1D506C9F323C18871901F98C;;
        *) return 1;;
    esac
    project=$(jq -er --arg channel "$channel" '.channels[$channel].project' "$policy") || return
    fingerprint=$(jq -er --arg channel "$channel" '.channels[$channel].fingerprint' "$policy") || return
    [[ $project == "$expected_project" && $fingerprint == "$expected_fingerprint" ]] || return 1
    PUBLIC_PROJECT=$project PUBLIC_FINGERPRINT=$fingerprint
}

# Resolve the assembler independently of the image's RPM trust database.
public_worker_tools() {
    local target=$1 policy=$2 mode=$3 worker
    local PUBLIC_PROJECT PUBLIC_FINGERPRINT
    public_channel "$target" "$policy" || return 1
    case $mode in
        public)
            worker=$(jq -er .build_tools.worker_channel "$policy") || return 1
            PUBLIC_TOOLS_DIGEST=$(jq -er .build_tools.worker_rpm_sha256 "$policy") || return 1
            [[ $worker == stable && $PUBLIC_TOOLS_DIGEST =~ ^[0-9a-f]{64}$ ]] || return 1;;
        copr-frozen)
            worker=$target
            PUBLIC_TOOLS_DIGEST='';;
        *) return 1;;
    esac
    public_channel "$worker" "$policy" || return 1
    PUBLIC_TOOLS_PROJECT=$PUBLIC_PROJECT
    PUBLIC_TOOLS_FINGERPRINT=$PUBLIC_FINGERPRINT
}

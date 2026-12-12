#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
peer=
stop_peer() {
    if [[ -n $peer ]]; then
        kill "$peer" 2>/dev/null || :
        wait "$peer" 2>/dev/null || :
        peer=
    fi
}
cleanup() {
    stop_peer
    find "$work" -depth -delete
}
trap cleanup EXIT
sha() { sha256sum < "$1" | cut -d ' ' -f1; }
digest=$(printf 'Android slot fixture' | sha256sum | cut -d ' ' -f1)
unit=$(printf 'Uke UFS' | sha256sum | cut -d ' ' -f1)
names=(protective_mbr primary_header primary_table backup_table backup_header)
roles=(dtbo init_boot vendor_boot recovery vbmeta_system odm product system system_dlkm system_ext vendor vendor_dlkm)
{
    printf 'UKE-GPT-CAPTURE 1\n4096 509666656256 %s\n' "$unit"
    for name in "${names[@]}"; do printf '%s 0 4096 %s\n' "$name" "$digest"; done
    printf '\0'
} > "$work/gpt"
gpt_sha=$(sha "$work/gpt")
printf '%s\n' "${roles[@]}" | jq -Rn --arg digest "$digest" '
    [inputs + ".img"] as $images |
    {schema_version:1,evidence_class:"source-built",boot_profile:"systemd-shared-v1",
     images:($images | map({key:.,value:$digest}) | from_entries),
     image_bytes:($images | map({key:.,value:4096}) | from_entries)}
' > "$work/cohort"
cohort_sha=$(sha "$work/cohort")
boot_roles=(boot vbmeta vbmeta_system)
for role in "${boot_roles[@]}"; do
    if [[ $role == boot ]]; then
        printf 'ANDROID!\n' > "$work/$role.img"
        truncate -s 96M "$work/$role.img"
    else
        printf 'AVB0%s\n' "$role" > "$work/$role.img"
        truncate -s 4096 "$work/$role.img"
    fi
    printf '%s %s %s\n' "$role" "$(stat -c %s -- "$work/$role.img")" "$(sha "$work/$role.img")"
done > "$work/boot-chain"

fresh_peer() {
    local i
    stop_peer
    socat PTY,raw,echo=0,link="$work/pc" PTY,raw,echo=0,link="$work/tablet" 2> "$work/socat.log" &
    peer=$!
    for ((i=0; i<40; ++i)); do
        [[ -c $work/pc && -c $work/tablet ]] && return
        sleep .1
    done
    return 1
}
respond() {
    local fault=$1 method version slot nonce sizes name value expected=ANDROID1
    if [[ $fault == backup* ]]; then expected=ANDROID2; fi
    exec 8<> "$work/tablet"
    IFS=' ' read -r -t 8 -u 8 method version slot nonce sizes
    [[ $method == GET && $version == "$expected" && $slot == a && $nonce =~ ^[a-f0-9]{64}$ &&
       $sizes == '4096 4096 4096 4096 4096 4096 4096 4096 4096 4096 4096 4096' ]]
    printf 'UKE-ANDROID-CAPTURE %s\n%s %s %s\n' "${version: -1}" "$slot" "$unit" "$nonce" >&8
    for name in "${names[@]}"; do printf '%s %s\n' "$name" "$digest" >&8; done
    for name in "${roles[@]}"; do
        value=$digest
        if [[ $fault == corrupt && $name == system ]]; then printf -v value '%064d' 0; fi
        printf '%s 4096 %s\n' "$name" "$value" >&8
    done
    if [[ $version == ANDROID2 ]]; then
        cat "$work/boot-chain" "$work/boot.img" "$work/vbmeta.img" >&8
        if [[ $fault == backup-corrupt ]]; then
            { printf 'X'; tail -c +2 -- "$work/vbmeta_system.img"; } >&8
        else
            cat "$work/vbmeta_system.img" >&8
        fi
    fi
    printf 'END %s\n' "$version" >&8
}
linux_client() {
    local receipt=$1
    shift
    timeout 55 bash "$repo/src/image/capture-android-slot.sh" "$work/pc" "$work/gpt" "$gpt_sha" a "$work/cohort" "$cohort_sha" "$receipt" "$@"
}
windows_client() {
    local receipt=$1
    shift
    if (( $# )); then set -- -BackupBootChain; fi
    timeout 55 "${PWSH:-pwsh}" -NoProfile -File "$repo/configs/images/rawhide-fastboot/capture-android-slot.ps1" \
        -Port "$(realpath "$work/pc")" -GptCapture "$work/gpt" -GptSha256 "$gpt_sha" -Slot a \
        -AndroidCohort "$work/cohort" -CohortSha256 "$cohort_sha" -OutputPath "$receipt" "$@"
}
check_client() {
    local client=$1 pid
    fresh_peer
    respond valid &
    pid=$!
    "$client" "$work/$client.json"
    wait "$pid"
    jq -e --arg gpt "$gpt_sha" --arg android "$cohort_sha" --arg unit "$unit" '
        .image_prefixes_verified and .slot=="a" and .gpt_capture_sha256==$gpt and
        .cohort_sha256==$android and .unit_identity_sha256==$unit
    ' "$work/$client.json" >/dev/null
    fresh_peer
    respond corrupt &
    pid=$!
    if "$client" "$work/$client-refused.json" >"$work/$client-refused.log" 2>&1; then exit 1; fi
    wait "$pid"
    [[ ! -e $work/$client-refused.json ]]

    fresh_peer
    respond backup &
    pid=$!
    "$client" "$work/$client-backup" --backup-boot-chain
    wait "$pid"
    for role in "${boot_roles[@]}"; do cmp "$work/$role.img" "$work/$client-backup/$role.img"; done
    jq -e --arg stamp "$(sha "$work/$client-backup/readback.txt")" '
        .image_prefixes_verified and .capture_sha256==$stamp and
        [.boot_chain[].role]==["boot","vbmeta","vbmeta_system"] and .boot_chain[0].bytes==100663296
    ' "$work/$client-backup/receipt.json" >/dev/null
    fresh_peer
    respond backup-corrupt &
    pid=$!
    if "$client" "$work/$client-refused-backup" --backup-boot-chain >"$work/$client-refused-backup.log" 2>&1; then exit 1; fi
    wait "$pid"
    [[ ! -e $work/$client-refused-backup ]]
}
check_client linux_client
if command -v "${PWSH:-pwsh}" >/dev/null; then check_client windows_client; fi
printf 'Android slot identity, full boot backups and corrupt image refusal passed.\n'

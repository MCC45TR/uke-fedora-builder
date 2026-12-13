#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host-only LUKS2 qualification using a private TPM simulator and regular files.
set -Eeuo pipefail
export LC_ALL=C
umask 077
trap 'printf "TPM2 LUKS qualification failed at line %s.\n" "$LINENO" >&2' ERR

[[ $# == 0 ]]
for command in swtpm tpm2_pcrextend systemd-cryptenroll cryptsetup jq; do
    command -v "$command" >/dev/null
done

work=$(mktemp -d /tmp/uke-tpm-luks.XXXXXXXX)
simulator_pid=
stop_simulator() {
    if [[ -n $simulator_pid ]]; then
        kill -TERM "$simulator_pid" 2>/dev/null || :
        wait "$simulator_pid" 2>/dev/null || :
        simulator_pid=
    fi
}
cleanup() {
    local result=$?
    stop_simulator
    if ((result != 0)) && [[ -f $work/simulator.log ]]; then
        tail -n 12 "$work/simulator.log" >&2
    fi
    find "$work" -depth -delete
    exit "$result"
}
trap cleanup EXIT

mkdir "$work/original-tpm" "$work/foreign-tpm"
tcti="swtpm:path=$work/tpm"
export TPM2TOOLS_TCTI="$tcti"
export SYSTEMD_TPM2_DEVICE="$tcti"
volume=$work/volume.luks
recovery=$work/recovery.key
boot_policy=$(printf 'Uke test boot policy' | sha256sum | cut -d ' ' -f1)
kernel_measurement=$(printf 'Uke test kernel' | sha256sum | cut -d ' ' -f1)
changed_measurement=$(printf 'Uke modified test kernel' | sha256sum | cut -d ' ' -f1)

start_simulator() {
    swtpm socket --tpm2 --tpmstate "dir=$1,mode=0600,lock" \
        --server "type=unixio,path=$work/tpm,mode=0600" \
        --ctrl "type=unixio,path=$work/tpm.ctrl,mode=0600" \
        --flags not-need-init,startup-clear > "$work/simulator.log" 2>&1 &
    simulator_pid=$!
    for _ in {1..100}; do
        if [[ -S $work/tpm && -S $work/tpm.ctrl ]]; then break; fi
        kill -0 "$simulator_pid"
        sleep 0.05
    done
    [[ -S $work/tpm && -S $work/tpm.ctrl ]]
    tpm2_pcrextend "7:sha256=$boot_policy" "11:sha256=$kernel_measurement"
}

verify_token_releases_volume_key() {
    local trial=$1
    cp --reflink=auto --sparse=always "$volume" "$trial"
    # The new recovery slot requires the existing sealed token to unlock LUKS.
    systemd-cryptenroll --unlock-tpm2-device="$tcti" --recovery-key "$trial" \
        > "$work/new-recovery.txt" 2> "$work/release.log"
    local new_recovery
    IFS= read -r new_recovery < "$work/new-recovery.txt"
    [[ -n $new_recovery ]]
    printf '%s' "$new_recovery" > "$work/new-recovery.key"
    cryptsetup open --test-passphrase --key-slot=2 --key-file "$work/new-recovery.key" "$trial"
}

verify_token_refuses() {
    local trial=$1 log=$2 before
    cp --reflink=auto --sparse=always "$volume" "$trial"
    before=$(sha256sum "$trial")
    if systemd-cryptenroll --unlock-tpm2-device="$tcti" --recovery-key "$trial" \
        > "$work/unexpected-recovery.txt" 2> "$log"; then
        printf 'The protected token unlocked with an unaccepted TPM state.\n' >&2
        return 1
    fi
    [[ ! -s $work/unexpected-recovery.txt && $(sha256sum "$trial") == "$before" ]]
    cryptsetup open --test-passphrase --key-slot=0 --key-file "$recovery" "$trial"
}

start_simulator "$work/original-tpm"
head -c 32 /dev/urandom > "$recovery"
truncate -s 32M "$volume"
cryptsetup -q luksFormat --type luks2 --key-file "$recovery" "$volume"
systemd-cryptenroll --unlock-key-file="$recovery" \
    --tpm2-device="$tcti" --tpm2-pcrs=7+11 "$volume"
cryptsetup luksDump --dump-json-metadata "$volume" | jq -e '
    (.keyslots | keys)==["0","1"] and
    ([.tokens[] | select(.type=="systemd-tpm2" and .keyslots==["1"])] | length)==1
' >/dev/null
volume_hash=$(sha256sum "$volume")
verify_token_releases_volume_key "$work/enrolled.luks"

stop_simulator
start_simulator "$work/original-tpm"
verify_token_releases_volume_key "$work/restarted.luks"
tpm2_pcrextend "11:sha256=$changed_measurement"
verify_token_refuses "$work/changed-pcr.luks" "$work/changed-pcr.log"
grep -Fq 'TPM policy does not match current system state' "$work/changed-pcr.log"

stop_simulator
start_simulator "$work/foreign-tpm"
verify_token_refuses "$work/foreign-tpm.luks" "$work/foreign-tpm.log"
[[ $(sha256sum "$volume") == "$volume_hash" ]]
printf 'LUKS2 TPM token released the key after simulator restart. Changed PCR and a different TPM were refused. Recovery verified.\n'

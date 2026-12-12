#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Verify on-device boot chain bytes after an acknowledged shared boot transfer.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail() { printf 'Shared boot readback refused. %s\n' "$1" >&2; exit 1; }
[[ $# == 6 && -c $1 && -f $2 && ! -L $2 && $3 =~ ^[a-f0-9]{64}$ &&
   -f $4 && ! -L $4 && $5 =~ ^[a-f0-9]{64}$ && ! -e $6 && ! -L $6 ]] ||
    fail "Usage: ${0##*/} SERIAL_DEVICE GPT_CAPTURE GPT_SHA256 FASTBOOT_RECEIPT RECEIPT_SHA256 NEW_RECEIPT"
port=$(realpath -e -- "$1")
output=$(realpath -m -- "$6")
work=$(mktemp -d "${output}.XXXXXXXX")
tty_settings=
trap 'if [[ -n $tty_settings ]]; then stty -F "$port" "$tty_settings" 2>/dev/null || :; fi; find "$work" -depth -delete' EXIT
digest() { sha256sum < "$1" | cut -d ' ' -f1; }
head -c 65537 -- "$2" > "$work/gpt"
head -c 8193 -- "$4" > "$work/transfer.jsonl"
gpt_sha=$(digest "$work/gpt") transfer_sha=$(digest "$work/transfer.jsonl")
[[ $(stat -c %s "$work/gpt") -le 65536 && $gpt_sha == "$3" &&
   $(stat -c %s "$work/transfer.jsonl") -le 8192 && $transfer_sha == "$5" ]] ||
   fail 'The GPT capture or transfer receipt differs from its reviewed digest.'

jq -ser --arg gpt "$gpt_sha" '
    def digest: type=="string" and test("^[a-f0-9]{64}$");
    def length_valid: type=="number" and .==floor and .>=256 and .<=1048576;
    . as $events | select(length==6) | .[0] as $start |
    select($start.schema==1 and $start.format=="uke-shared-boot-fastboot-write" and $start.event=="started" and
           ($start.action|IN("install","restore")) and ($start.slot|IN("a","b")) and
           $start.gpt_capture_sha256==$gpt and ($start.reviewed_bundle_sha256|digest) and
           ($start.android_backup_sha256|digest) and ($start.boot_chain|type)=="array" and
           ($start.boot_chain|map(.role))==["boot","vbmeta","vbmeta_system"] and
           ($start.boot_chain[0].bytes==100663296) and
           all($start.boot_chain[]; (.sha256|digest) and (if .role=="boot" then true else (.bytes|length_valid) end))) |
    select(all(0,1; . as $i | $start.boot_chain[$i] as $image |
        ($image.role+"_"+$start.slot) as $partition |
        $events[1+2*$i]=={event:"attempt",$partition,sha256:$image.sha256} and
        $events[2+2*$i]=={event:"fastboot_acknowledged",$partition,sha256:$image.sha256,device_bytes_verified:false})) |
    select($events[5]=={event:"transfers_complete",device_bytes_verified:false}) |
    $start
' "$work/transfer.jsonl" > "$work/start.json" || fail 'The shared boot transfer did not finish for this GPT capture.'
slot=$(jq -er .slot "$work/start.json")
roles=(protective_mbr primary_header primary_table backup_table backup_header)
{
    IFS= read -r version
    IFS= read -r geometry
    [[ $version == 'UKE-GPT-CAPTURE 1' &&
       $geometry =~ ^(512|4096)\ [1-9][0-9]{4,11}\ ([a-f0-9]{64})$ ]] || fail 'A bound Uke GPT capture is required.'
    unit=${BASH_REMATCH[2]}
    for role in "${roles[@]}"; do
        IFS= read -r line
        [[ $line =~ ^"$role"\ (0|[1-9][0-9]{0,11})\ (512|4096|16384)\ ([a-f0-9]{64})$ ]] ||
            fail 'Unexpected GPT region stamp.'
        printf '%s %s\n' "$role" "${BASH_REMATCH[3]}"
    done
} < "$work/gpt" > "$work/gpt-regions"
nonce=$(od -An -v -N32 -tx1 /dev/urandom | tr -d ' \n')
[[ $nonce =~ ^[a-f0-9]{64}$ ]] || fail 'Cannot allocate a fresh boot chain challenge.'
sizes=$(jq -er '.boot_chain | map(.bytes|tostring) | join(" ")' "$work/start.json")
{
    printf 'UKE-BOOTCHAIN-CAPTURE 1\n%s %s %s\n' "$slot" "$unit" "$nonce"
    cat "$work/gpt-regions"
    jq -er '.boot_chain[] | [.role,(.bytes|tostring),.sha256] | join(" ")' "$work/start.json"
    printf 'END BOOTCHAIN1\n'
} > "$work/expected"

tty_settings=$(stty -F "$port" -g)
stty -F "$port" raw -echo clocal -crtscts
exec 3<> "$port"
printf 'GET BOOTCHAIN1 %s %s %s\n' "$slot" "$nonce" "$sizes" >&3
for ((i=0; i<11; ++i)); do
    IFS= read -r -u 3 -t "$((i==0 ? 170 : 6))" -n 160 line ||
        fail 'The provisioning profile did not return the complete boot chain readback.'
    printf '%s\n' "$line"
done > "$work/observed"
exec 3>&-
cmp -s "$work/expected" "$work/observed" || fail 'The physical boot chain bytes, slot or GPT differ from the verified transfer.'
jq -n --arg unit "$unit" --arg nonce "$nonce" --arg transfer "$transfer_sha" \
    --arg readback "$(digest "$work/observed")" --slurpfile start "$work/start.json" '
    $start[0] | {schema:1,format:"uke-shared-boot-device-readback",action,slot,reviewed_bundle_sha256,gpt_capture_sha256,
        android_backup_sha256,unit_identity_sha256:$unit,transfer_receipt_sha256:$transfer,challenge:$nonce,
        readback_sha256:$readback,boot_chain,device_bytes_verified:true}
' > "$work/receipt.json"
ln -T -- "$work/receipt.json" "$output" || fail 'The readback receipt already exists.'
printf '%s\n' "$output"

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Check both host clients against the reviewed target GPT and a mock bootloader.
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT

export FASTBOOT=$work/fastboot
export TEST_CALLS=$work/calls
cat > "$FASTBOOT" <<'MOCK'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$TEST_CALLS"
if [[ $1 == devices ]]; then
    printf '%s\tfastboot\n' "${TEST_DEVICE:-uke-fixture}"
    exit 0
fi
[[ $1 == -s && $2 == uke-fixture ]]
if [[ $3 == erase && $# == 4 ]]; then
    [[ $4 == userdata ]]
    printf '%s\n' "$4" >> "$TEST_CALLS.erases"
    if [[ -n ${TEST_PROTOCOL_ENDPOINT:-} ]]; then
        exec "$TEST_REAL_FASTBOOT" -s "$TEST_PROTOCOL_ENDPOINT" erase "$4"
    fi
    if [[ ${TEST_ERASE_NO_ACK:-0} != 1 ]]; then printf "Erasing 'userdata'                                  OKAY [  0.001s]\n" >&2; fi
    exit 0
fi
if [[ $3 == flash && $# == 5 ]]; then
    [[ $4 == linux || $4 == uke_boot_state || $4 == boot_b || $4 == vbmeta_b ]]
    hash=$(sha256sum < "$5" | cut -d ' ' -f 1)
    printf '%s %s\n' "$4" "$hash" >> "$TEST_CALLS.writes"
    [[ $4 != "${TEST_FAIL_WRITE:-}" ]] || exit 1
    if [[ -n ${TEST_PROTOCOL_ENDPOINT:-} ]]; then
        exec "$TEST_REAL_FASTBOOT" -s "$TEST_PROTOCOL_ENDPOINT" flash "$4" "$5"
    fi
    exit 0
fi
[[ $3 == getvar && $# == 4 ]]
case $4 in
    product) result=uke ;;
    is-userspace) result=${TEST_USERSPACE:-no} ;;
    unlocked) result=${TEST_UNLOCKED:-yes} ;;
    slot-count) result=2 ;;
    snapshot-update-status) result=${TEST_SNAPSHOT:-none} ;;
    current-slot)
        result=${TEST_SLOT:-b}
        if [[ ${TEST_SWITCH_AFTER_WRITE:-0} == 1 && -s $TEST_CALLS.writes ]]; then result=a; fi
        ;;
    has-slot:boot|has-slot:vbmeta|has-slot:vbmeta_system) result=${TEST_HAS_SLOT:-yes} ;;
    has-slot:*) result=${TEST_HAS_SLOT:-no} ;;
    partition-size:userdata) result=$TEST_USERDATA ;;
    partition-size:linux) result=${TEST_LINUX:-0xa00000000} ;;
    partition-size:uke_boot_state) result=0x400000 ;;
    partition-size:boot_b) result=0x6000000 ;;
    partition-size:vbmeta_b|partition-size:vbmeta_system_b) result=0x2000 ;;
    *) exit 1 ;;
esac
printf '(bootloader) %s:    %s\n' "$4" "$result" >&2
MOCK
chmod 700 "$FASTBOOT"

digest() { sha256sum < "$1" | cut -d ' ' -f1; }
bundle=$work/bundle
mkdir "$bundle"
setup_userdata=$((0x1000000000))
stock_userdata=$((0x37d7700000))
unit=$(printf 'a1%.0s' {1..32})

emit_capture() {
    local source=$1 identity=$2 output=$3 i
    {
        printf 'UKE-GPT-CAPTURE 1\n%s %s %s\n' "$sector" "$capacity" "$identity"
        for i in "${!names[@]}"; do
            printf '%s %s %s %s\n' "${names[i]}" "${offsets[i]}" "${lengths[i]}" "$(digest "$source.${names[i]}")"
        done
        for i in "${!names[@]}"; do cat "$source.${names[i]}"; done
    } > "$output"
}

fixture() {
    local action=$1 i source
    sector=$2
    capacity=$((240*1024*1024*1024))
    names=(protective_mbr primary_header primary_table backup_table backup_header)
    lengths=("$sector" "$sector" 16384 16384 "$sector")
    offsets=(0 "$sector" "$((2*sector))" "$((capacity-sector-16384))" "$((capacity-sector))")
    for source in preimage target; do
        for i in "${!names[@]}"; do
            printf '%s-%s\n' "$source" "${names[i]}" > "$work/$source.${names[i]}"
            truncate -s "${lengths[i]}" "$work/$source.${names[i]}"
        done
    done
    {
        printf 'UKE-GPT-APPLY 1\n%s %s %s %s\n' "$sector" "$capacity" "$action" "$unit"
        for source in preimage preimage target; do
            for i in "${!names[@]}"; do cat "$work/$source.${names[i]}"; done
        done
    } > "$bundle/gpt-transaction.bin"
    jq -n --arg action "$action" --arg sha "$(digest "$bundle/gpt-transaction.bin")" \
        --argjson stock "$stock_userdata" --argjson split "$setup_userdata" '
      {schema:1,format:"uke-pc-partition-bundle",$action,serial:"uke-fixture",gpt_transaction_sha256:$sha,
       verified_on_regular_image:true,requires_live_identity_binding:true,applied_to_device:false,
       new_rows:(if $action=="setup" then [
           {role:"userdata",label:"userdata",bytes:$split},
           {role:"linux",label:"linux",bytes:42949672960},
           {role:"uke_boot_state",label:"uke_boot_state",bytes:4194304}]
       else [{role:"userdata",label:"userdata",bytes:$stock}] end)}
    ' > "$bundle/partition-bundle.json"
    manifest_sha=$(digest "$bundle/partition-bundle.json")
    if [[ $action == setup ]]; then
        printf -v TEST_USERDATA '0x%x' "$setup_userdata"
    else
        printf -v TEST_USERDATA '0x%x' "$stock_userdata"
    fi
    export TEST_USERDATA
    emit_capture "$work/target" "$unit" "$work/fresh"
    emit_capture "$work/preimage" "$unit" "$work/stale"
    emit_capture "$work/target" "$(printf 'b2%.0s' {1..32})" "$work/other-ufs"
    cp "$work/fresh" "$work/damaged"
    printf X | dd of="$work/damaged" bs=1 seek="$(( $(stat -c %s "$work/damaged") - 1 ))" conv=notrunc status=none
}

bash_client() { bash "$repo/src/image/apply-gpt-serial.sh" --verify-readback "$1" "$bundle" "$manifest_sha"; }
pwsh=${PWSH:-pwsh}
ps_client() {
    "$pwsh" -NoProfile -File "$repo/configs/images/rawhide-fastboot/apply-gpt.ps1" \
        -VerifyReadback "$1" -BundlePath "$bundle" -ReviewedSha256 "$manifest_sha"
}

refuse() {
    if "$@" > "$work/refused.out" 2>&1; then
        printf 'Unexpected GPT readback acceptance: %s\n' "$1" >&2
        exit 1
    fi
}

verify_client() {
    local client=$1 action=$2 capture
    : > "$TEST_CALLS"
    "$client" "$work/fresh" > "$work/pass.out"
    grep -Fq "$(digest "$bundle/gpt-transaction.bin")" "$work/pass.out"
    if [[ $action == setup ]]; then
        grep -Fqx -- '-s uke-fixture getvar partition-size:linux' "$TEST_CALLS"
        grep -Fqx -- '-s uke-fixture getvar partition-size:uke_boot_state' "$TEST_CALLS"
    fi
    : > "$TEST_CALLS"
    for capture in stale damaged other-ufs; do refuse "$client" "$work/$capture"; done
    [[ ! -s $TEST_CALLS ]]
    TEST_USERDATA=0x4 refuse "$client" "$work/fresh"
    TEST_DEVICE=other-device refuse "$client" "$work/fresh"
    if [[ $action == setup ]]; then
        TEST_LINUX=0x1000 refuse "$client" "$work/fresh"
        TEST_SNAPSHOT=merging refuse "$client" "$work/fresh"
        TEST_USERSPACE=yes refuse "$client" "$work/fresh"
        TEST_UNLOCKED=no refuse "$client" "$work/fresh"
    fi
    awk '$1 != "devices" && $3 != "getvar" {exit 1}' "$TEST_CALLS"
}

for action in setup restore-default; do
    for size in 512 4096; do
        fixture "$action" "$size"
        verify_client bash_client "$action"
        if command -v "$pwsh" >/dev/null; then verify_client ps_client "$action"; fi
    done
done
printf 'Both GPT copies, UFS identity, and the corresponding Fastboot layout passed readback checks.\n'

# Replay a setup with digest-sealed staging data. The mock accepts only
# unslotted Fedora/state transfers and never talks to a device.
fixture setup 4096
staged="$work/staged files"
mkdir "$staged"
{
    printf '\x3a\xff\x26\xed\x01\x00\x00\x00\x1c\x00\x0c\x00\x00\x10\x00\x00'
    printf '\x00\x00\x20\x00\x02\x00\x00\x00\x00\x00\x00\x00'
    printf '\xc2\xca\x00\x00\x01\x00\x00\x00\x10\x00\x00\x00\x78\x56\x34\x12'
    printf '\xc3\xca\x00\x00\xff\xff\x1f\x00\x0c\x00\x00\x00'
} > "$staged/linux.img"
truncate -s 4194304 "$staged/uke_boot_state.img"
cp "$staged/uke_boot_state.img" "$bundle/uke_boot_state.img"
state_sha=$(digest "$bundle/uke_boot_state.img")
fedora_sha=$(digest "$staged/linux.img")
archive_sha=$(printf 'a2%.0s' {1..32})
boot_backup=$work/android-backup
mkdir "$boot_backup"
for role in boot vbmeta vbmeta_system; do
    case $role in
        boot)
            printf 'ANDROID! previous boot' > "$boot_backup/$role.img"
            printf 'ANDROID! shared boot' > "$staged/shared-$role.img"
            truncate -s 96M "$boot_backup/$role.img" "$staged/shared-$role.img"
            ;;
        vbmeta)
            printf 'AVB0previous root' > "$boot_backup/$role.img"
            printf 'AVB0shared root' > "$staged/shared-$role.img"
            truncate -s 8192 "$boot_backup/$role.img" "$staged/shared-$role.img"
            ;;
        vbmeta_system)
            printf 'AVB0same child' > "$boot_backup/$role.img"
            truncate -s 8192 "$boot_backup/$role.img"
            head -c 4096 "$boot_backup/$role.img" > "$staged/shared-$role.img"
            ;;
    esac
    jq -nc --arg partition "$role" --arg member "shared-$role.img" \
        --arg sha256 "$(digest "$staged/shared-$role.img")" --argjson stored_bytes "$(stat -c %s "$staged/shared-$role.img")" '
        {$partition,operation:"flash",source:{kind:"zip-member",$member,$sha256,$stored_bytes}}'
done > "$work/shared.jsonl"
jq -n --slurpfile entries "$work/shared.jsonl" '
    {schema_version:1,evidence_class:"source-built",boot_profile:"systemd-shared-v1",
    images:($entries|map({key:(.partition+".img"),value:.source.sha256})|from_entries),
    image_bytes:($entries|map({key:(.partition+".img"),value:.source.stored_bytes})|from_entries)}
' > "$staged/shared-android-cohort.json"
android_sha=$(digest "$staged/shared-android-cohort.json")
nonce=$(printf 'a3%.0s' {1..32})
{
    printf 'UKE-ANDROID-CAPTURE 2\nb %s %s\n' "$unit" "$nonce"
    for name in "${names[@]}"; do printf '%s %s\n' "$name" "$(digest "$work/target.$name")"; done
    for role in dtbo init_boot vendor_boot recovery vbmeta_system odm product system system_dlkm system_ext vendor vendor_dlkm; do
        hash=$android_sha
        if [[ $role == vbmeta_system ]]; then hash=$(digest "$staged/shared-$role.img"); fi
        printf '%s 4096 %s\n' "$role" "$hash"
    done
    for role in boot vbmeta vbmeta_system; do
        printf '%s %s %s\n' "$role" "$(stat -c %s "$boot_backup/$role.img")" "$(digest "$boot_backup/$role.img")"
    done
    printf 'END ANDROID2\n'
} > "$boot_backup/readback.txt"
jq -n --arg gpt "$(digest "$work/fresh")" --arg stamp "$(digest "$boot_backup/readback.txt")" \
    --arg unit "$unit" --arg nonce "$nonce" --arg android "$android_sha" \
    --rawfile readback "$boot_backup/readback.txt" '
    {schema:1,format:"uke-installed-android-slot",slot:"b",image_prefixes_verified:true,
     unit_identity_sha256:$unit,challenge:$nonce,gpt_capture_sha256:$gpt,cohort_sha256:$android,capture_sha256:$stamp,
     boot_chain:($readback|split("\n")[-5:-2]|map(split(" ")|
                 {role:.[0],member:(.[0]+".img"),bytes:(.[1]|tonumber),sha256:.[2]}))}
' > "$boot_backup/receipt.json"
jq -n --arg archive "$archive_sha" --arg state "$state_sha" --arg fedora "$fedora_sha" \
    --arg android "$android_sha" --slurpfile shared "$work/shared.jsonl" \
    --argjson stored "$(stat -c %s "$staged/linux.img")" '
    {schema:1,format:"uke-shared-fastboot-payload-plan",archive_sha256:$archive,requires_post_gpt_readback:true,
     shared_boot:{requires_installed_android_cohort:true,receipt_sha256:$android,images:$shared},
     android_userdata:{partition:"userdata",operation:"recreate",filesystem:"f2fs",partition_bytes:68719476736},
     fedora:[{partition:"linux",partition_bytes:42949672960,operation:"flash",
              source:{kind:"zip-member",member:"userdata.img",sha256:$fedora,stored_bytes:$stored,expanded_bytes:8589934592}}],
     boot_state:{partition:"uke_boot_state",partition_bytes:4194304,operation:"flash",
                 source:{kind:"verified-bundle",file:"uke_boot_state.img",sha256:$state,stored_bytes:4194304}}}
' > "$bundle/payload-plan.json"
payload_sha=$(digest "$bundle/payload-plan.json")
resume_dir=$work/resume-checkpoint
mkdir "$resume_dir"
printf '%s\n' '{"schema":1,"action":"setup"}' > "$resume_dir/request.json"
jq -n --arg archive "$archive_sha" --arg request "$(digest "$resume_dir/request.json")" '
    {serial:"uke-fixture",archive_sha256:$archive,request_sha256:$request}' > "$resume_dir/receipt.json"
jq --arg archive "$archive_sha" --arg state "$state_sha" --arg plan "$payload_sha" \
    --arg request "$(digest "$resume_dir/request.json")" --arg receipt "$(digest "$resume_dir/receipt.json")" '
    . + {archive_sha256:$archive,state_image_sha256:$state,payload_plan_sha256:$plan,request_sha256:$request,receipt_sha256:$receipt}
' "$bundle/partition-bundle.json" > "$work/manifest"
mv -- "$work/manifest" "$bundle/partition-bundle.json"
manifest_sha=$(digest "$bundle/partition-bundle.json")

jq --arg reviewed "$manifest_sha" --arg plan "$payload_sha" '
    {schema:1,format:"uke-shared-payload-staging",reviewed_bundle_sha256:$reviewed,payload_plan_sha256:$plan,
     archive_sha256:.archive_sha256,receipt_sha256:.shared_boot.receipt_sha256,
     requires_post_gpt_readback:true,requires_installed_android_cohort:true,
     files:[(.fedora[] | {phase:"fedora",partition,member:.source.member,file:"linux.img",
                    stored_bytes:.source.stored_bytes,sha256:.source.sha256}),
            (.boot_state | {phase:"boot-state",partition,member:.source.file,file:.source.file,
                    stored_bytes:.source.stored_bytes,sha256:.source.sha256}),
            (.shared_boot.images[] | {phase:"shared-boot",partition,member:.source.member,file:.source.member,
                    stored_bytes:.source.stored_bytes,sha256:.source.sha256})]}
' "$bundle/payload-plan.json" > "$staged/staged-payloads.json"

bash_write() {
    bash "$repo/src/image/apply-gpt-serial.sh" --verify-readback "$1" "$bundle" "$manifest_sha" --write-fedora "$staged" "$2"
}
ps_write() {
    "$pwsh" -NoProfile -File "$repo/configs/images/rawhide-fastboot/apply-gpt.ps1" \
        -VerifyReadback "$1" -BundlePath "$bundle" -ReviewedSha256 "$manifest_sha" -WriteFedora "$staged" -WriteReceipt "$2"
}
refuse_write() {
    local client=$1 capture=$2 phrase=$3 receipt=$4
    if printf '%s\n' "$phrase" | "$client" "$capture" "$receipt" > "$work/write-refused.log" 2>&1; then
        printf 'Unexpected write acceptance: %s\n' "$client" >&2
        exit 1
    fi
}
verify_writer() {
    local client=$1 receipt=$work/"$1-success.jsonl" incomplete=$work/"$1-incomplete.jsonl"
    : > "$TEST_CALLS.writes"
    printf 'WRITE FEDORA\n' | "$client" "$work/fresh" "$receipt"
    printf 'linux %s\nuke_boot_state %s\n' "$fedora_sha" "$state_sha" | cmp - "$TEST_CALLS.writes"
    jq -se '
        ([.[].event] == ["started","attempt","fastboot_acknowledged","attempt","fastboot_acknowledged","transfers_complete"]) and
        all(.[] | select(.event=="fastboot_acknowledged" or .event=="transfers_complete"); .device_bytes_verified==false)
    ' "$receipt" >/dev/null

    : > "$TEST_CALLS.writes"
    refuse_write "$client" "$work/stale" 'WRITE FEDORA' "$work/should-not-exist"
    refuse_write "$client" "$work/fresh" NO "$work/should-not-exist"
    refuse_write "$client" "$work/fresh" 'WRITE FEDORA' "$receipt"
    TEST_HAS_SLOT=yes refuse_write "$client" "$work/fresh" 'WRITE FEDORA' "$work/should-not-exist"
    cp "$staged/linux.img" "$work/image.backup"
    printf X >> "$staged/linux.img"
    refuse_write "$client" "$work/fresh" 'WRITE FEDORA' "$work/should-not-exist"
    mv -T -- "$work/image.backup" "$staged/linux.img"
    [[ ! -s $TEST_CALLS.writes && ! -e $work/should-not-exist ]]

    TEST_FAIL_WRITE=linux refuse_write "$client" "$work/fresh" 'WRITE FEDORA' "$incomplete"
    printf 'linux %s\n' "$fedora_sha" | cmp - "$TEST_CALLS.writes"
    jq -se '[.[].event] == ["started","attempt","write_failed"]' "$incomplete" >/dev/null

    : > "$TEST_CALLS.writes"
    receipt=$work/"$1-slot-changed.jsonl"
    TEST_SWITCH_AFTER_WRITE=1 refuse_write "$client" "$work/fresh" 'WRITE FEDORA' "$receipt"
    printf 'linux %s\n' "$fedora_sha" | cmp - "$TEST_CALLS.writes"
    jq -se '[.[].event] == ["started","attempt","fastboot_acknowledged"]' "$receipt" >/dev/null
}
verify_writer bash_write
if command -v "$pwsh" >/dev/null; then verify_writer ps_write; fi
printf 'Fedora Fastboot writes were restricted to reviewed unslotted images. Failure stopped before the boot-state write.\n'

bash_erase() {
    bash "$repo/src/image/apply-gpt-serial.sh" --verify-readback "$1" "$bundle" "$manifest_sha" --clean-android "$2"
}
ps_erase() {
    "$pwsh" -NoProfile -File "$repo/configs/images/rawhide-fastboot/apply-gpt.ps1" \
        -VerifyReadback "$1" -BundlePath "$bundle" -ReviewedSha256 "$manifest_sha" -CleanAndroid "$2"
}
verify_eraser() {
    local client=$1 receipt=$work/"$1-success.jsonl" incomplete=$work/"$1-incomplete.jsonl"
    : > "$TEST_CALLS.erases"
    refuse_write "$client" "$work/stale" 'ERASE ANDROID USERDATA' "$work/erase-refused"
    refuse_write "$client" "$work/fresh" 'ERASE USERDATA' "$work/erase-refused"
    TEST_HAS_SLOT=yes refuse_write "$client" "$work/fresh" 'ERASE ANDROID USERDATA' "$work/erase-refused"
    [[ ! -s $TEST_CALLS.erases && ! -e $work/erase-refused ]]
    printf 'ERASE ANDROID USERDATA\n' | "$client" "$work/fresh" "$receipt"
    printf 'userdata\n' | cmp - "$TEST_CALLS.erases"
    jq -se '[.[].event]==["erase_started","fastboot_acknowledged"] and
        .[0].partition=="userdata" and .[1].device_bytes_verified==false' "$receipt" >/dev/null
    TEST_ERASE_NO_ACK=1 refuse_write "$client" "$work/fresh" 'ERASE ANDROID USERDATA' "$incomplete"
    jq -se '[.[].event]==["erase_started","erase_not_acknowledged"]' "$incomplete" >/dev/null
}
verify_eraser bash_erase
if command -v "$pwsh" >/dev/null; then verify_eraser ps_erase; fi
printf 'Android clean-install confirmation and userdata-only erase checks passed.\n'

bash_shared_boot() {
    local capture=$1 receipt=$2 command=$3
    if [[ $command == restore ]]; then
        set -- --restore-shared-boot "$boot_backup" "$receipt"
    else
        set -- --write-shared-boot "$staged" "$boot_backup" "$receipt"
    fi
    bash "$repo/src/image/apply-gpt-serial.sh" --verify-readback "$capture" "$bundle" "$manifest_sha" "$@"
}
ps_shared_boot() {
    local capture=$1 receipt=$2 command=$3
    if [[ $command == restore ]]; then set -- -RestoreSharedBoot; else set -- -WriteSharedBoot "$staged"; fi
    "$pwsh" -NoProfile -File "$repo/configs/images/rawhide-fastboot/apply-gpt.ps1" \
        -VerifyReadback "$capture" -BundlePath "$bundle" -ReviewedSha256 "$manifest_sha" \
        -AndroidBootBackup "$boot_backup" -BootReceipt "$receipt" "$@"
}
verify_shared_boot_writer() {
    local client=$1 receipt=$work/"$1-install.jsonl" restore=$work/"$1-restore.jsonl"
    local refusal=$work/"$1-refusal.jsonl" partial=$work/"$1-partial.jsonl"
    : > "$TEST_CALLS.writes"
    if printf 'WRITE SHARED BOOT\n' | TEST_SLOT=a "$client" "$work/fresh" "$refusal" install; then exit 1; fi
    if printf 'NO\n' | "$client" "$work/fresh" "$refusal" install; then exit 1; fi
    printf X >> "$boot_backup/vbmeta.img"
    if printf 'WRITE SHARED BOOT\n' | "$client" "$work/fresh" "$refusal" install; then exit 1; fi
    truncate -s 8192 "$boot_backup/vbmeta.img"
    [[ ! -e $refusal && ! -s $TEST_CALLS.writes ]]
    if printf 'WRITE SHARED BOOT\n' | TEST_FAIL_WRITE=vbmeta_b "$client" "$work/fresh" "$partial" install; then exit 1; fi
    jq -se '.[-1].event=="write_failed" and .[-1].partition=="vbmeta_b"' "$partial" >/dev/null
    : > "$TEST_CALLS.writes"
    printf 'WRITE SHARED BOOT\n' | "$client" "$work/fresh" "$receipt" install
    printf 'boot_b %s\nvbmeta_b %s\n' "$(digest "$staged/shared-boot.img")" "$(digest "$staged/shared-vbmeta.img")" |
        cmp - "$TEST_CALLS.writes"
    jq -se '.[0].action=="install" and .[-1].event=="transfers_complete"' "$receipt" >/dev/null
    : > "$TEST_CALLS.writes"
    printf 'RESTORE ANDROID BOOT\n' | "$client" "$work/fresh" "$restore" restore
    printf 'boot_b %s\nvbmeta_b %s\n' "$(digest "$boot_backup/boot.img")" "$(digest "$boot_backup/vbmeta.img")" |
        cmp - "$TEST_CALLS.writes"
    jq -se '.[0].action=="restore" and .[-1].event=="transfers_complete"' "$restore" >/dev/null
}
verify_shared_boot_writer bash_shared_boot
if command -v "$pwsh" >/dev/null; then verify_shared_boot_writer ps_shared_boot; fi
printf 'Shared boot install and restore write only the verified slot boot and vbmeta partitions.\n'

# The next invocation can trust completed receipts only for the same plan and GPT.
cp -a "$bundle" "$resume_dir/gpt-bundle"
mkdir "$resume_dir/android-boot"
cp "$boot_backup/receipt.json" "$resume_dir/android-boot/"
jq -n --arg reviewed "$manifest_sha" '
    {schema:1,format:"uke-pc-install-checkpoint",action:"setup",serial:"uke-fixture",slot:"b",
     reviewed_bundle_sha256:$reviewed,can_reboot:true}
' > "$resume_dir/install-checkpoint.json"
checkpoint=(bash "$repo/src/image/check-shared-install.sh" "$resume_dir" "$archive_sha")
"${checkpoint[@]}" b - | jq -e '.started==false' >/dev/null
"${checkpoint[@]}" b "$work/fresh" | jq -e '.backup and (.fedora|not) and (.erase|not) and (.boot|not)' >/dev/null
cp "$work/bash_write-success.jsonl" "$resume_dir/write-fedora.jsonl"
cp "$work/bash_erase-incomplete.jsonl" "$resume_dir/erase-android.jsonl"
refuse "${checkpoint[@]}" b "$work/fresh"
cp "$work/bash_erase-success.jsonl" "$resume_dir/erase-android.jsonl"
"${checkpoint[@]}" b "$work/fresh" | jq -e '.backup and .fedora and .erase and (.boot|not)' >/dev/null
cp "$work/bash_shared_boot-install.jsonl" "$resume_dir/write-boot.jsonl"
"${checkpoint[@]}" b "$work/fresh" | jq -e '.backup and .fedora and .erase and .boot' >/dev/null
refuse "${checkpoint[@]}" a "$work/fresh"
refuse "${checkpoint[@]}" b "$work/other-ufs"
if command -v "$pwsh" >/dev/null; then
    cp "$work/ps_write-success.jsonl" "$resume_dir/write-fedora.jsonl"
    cp "$work/ps_erase-success.jsonl" "$resume_dir/erase-android.jsonl"
    cp "$work/ps_shared_boot-install.jsonl" "$resume_dir/write-boot.jsonl"
    "${checkpoint[@]}" b "$work/fresh" | jq -e '.fedora and .erase and .boot' >/dev/null
fi
printf 'Restart recognizes complete Bash and PowerShell transfers and refuses interrupted erases or mismatched devices.\n'

if command -v socat >/dev/null; then
    bootchain_peer=
    stop_bootchain_peer() {
        if [[ -n $bootchain_peer ]]; then
            kill "$bootchain_peer" 2>/dev/null || :
            wait "$bootchain_peer" 2>/dev/null || :
            bootchain_peer=
        fi
    }
    trap 'stop_bootchain_peer; find "$work" -depth -delete' EXIT
    bootchain_fixture() {
        local journal=$1 fault=$2 method version slot nonce sizes
        exec 9<> "$work/bootchain-tablet"
        IFS=' ' read -r -t 10 -u 9 method version slot nonce sizes
        [[ $method == GET && $version == BOOTCHAIN1 && $slot == b && $nonce =~ ^[a-f0-9]{64}$ &&
           $sizes == '100663296 8192 8192' ]]
        if [[ $fault == nonce ]]; then printf -v nonce '%064d' 0; fi
        {
            printf 'UKE-BOOTCHAIN-CAPTURE 1\n%s %s %s\n' "$slot" "$unit" "$nonce"
            head -n7 "$work/fresh" | awk 'NR>2 {print $1,$4}'
            jq -sr --arg fault "$fault" '.[0].boot_chain[] |
                [.role,.bytes,(if $fault=="bytes" and .role=="vbmeta_system" then ("0"*64) else .sha256 end)] | join(" ")' "$journal"
            printf 'END BOOTCHAIN1\n'
        } >&9
    }
    start_serial_peer() {
        local i
        stop_bootchain_peer
        socat PTY,raw,echo=0,link="$work/bootchain-pc" PTY,raw,echo=0,link="$work/bootchain-tablet" > "$work/bootchain-peer.log" 2>&1 &
        bootchain_peer=$!
        for ((i=0; i<40; ++i)); do
            if [[ -c $work/bootchain-pc && -c $work/bootchain-tablet ]]; then break; fi
            sleep .1
        done
        [[ -c $work/bootchain-pc && -c $work/bootchain-tablet ]]
    }
    # Refuse a malformed geometry before waiting for metadata or reading the body.
    # Valid headers receive a deliberately invalid body so the importer's
    # rejection confirms that both supported sector sizes reached that step.
    check_geometry() {
        local geometry=$1 request receiver rc=0
        local reason='Invalid GPT capture geometry.'
        start_serial_peer
        exec 9<> "$work/bootchain-tablet"
        UKE_GPT_WORK_DIRECTORY="$work/gpt-cache" timeout 4 bash "$repo/src/image/capture-gpt-serial.sh" "$work/bootchain-pc" /bin/false "$work/refused-gpt" \
            > "$work/refused-geometry.log" 2>&1 &
        receiver=$!
        IFS= read -r -u 9 -t 3 request
        [[ $request == 'GET GPT1' ]]
        printf 'UKE-GPT-CAPTURE 1\n%s\n' "$geometry" >&9
        if [[ $# == 2 ]]; then
            reason='GPT capture refused. Unexpected GPT region.'
            printf 'invalid\n%.0s' {1..5} >&9
            timeout 3 head -c "$((3 * $2 + 32768))" /dev/zero >&9
        fi
        wait "$receiver" || rc=$?
        exec 9>&-
        stop_bootchain_peer
        [[ $rc == 1 && ! -e $work/refused-gpt ]]
        grep -Fxq "$reason" "$work/refused-geometry.log"
    }
    check_geometry '1024 67108864 -'
    check_geometry '4096 67108865 -'
    check_geometry '512 65024 -'
    check_geometry '4096 549755817984 -'
    check_geometry '512 067108864 -'
    check_geometry '4096 67108864 invalid'
    check_geometry '4096 67108864 - extra'
    check_geometry '512 65536 -' 512
    check_geometry "4096 549755813888 $unit" 4096
    printf 'Accepted both sector sizes and rejected seven malformed GPT headers before reading serial data.\n'
    verify_bootchain() {
        local client=$1 journal=$2 output=$3 fault=$4 responder
        start_serial_peer
        if [[ $fault != journal ]]; then
            bootchain_fixture "$journal" "$fault" &
            responder=$!
        fi
        if [[ $client == bash ]]; then
            set -- bash "$repo/src/image/verify-bootchain-serial.sh" "$work/bootchain-pc" "$work/fresh" \
                "$(digest "$work/fresh")" "$journal" "$(digest "$journal")" "$output"
        else
            set -- "$pwsh" -NoProfile -File "$repo/configs/images/rawhide-fastboot/verify-bootchain.ps1" \
                -Port "$(realpath "$work/bootchain-pc")" -GptCapture "$work/fresh" -GptSha256 "$(digest "$work/fresh")" \
                -TransferReceipt "$journal" -TransferSha256 "$(digest "$journal")" -OutputPath "$output"
        fi
        if [[ $fault == valid ]]; then
            if ! timeout 14 "$@" > "$work/bootchain-client.log" 2>&1; then
                cat "$work/bootchain-client.log" >&2
                exit 1
            fi
            jq -e --arg unit "$unit" --arg transfer "$(digest "$journal")" --slurpfile journal "$journal" '
                .format=="uke-shared-boot-device-readback" and .device_bytes_verified==true and
                .unit_identity_sha256==$unit and .transfer_receipt_sha256==$transfer and
                .action==$journal[0].action and .boot_chain==$journal[0].boot_chain
            ' "$output" >/dev/null
        else
            if timeout 14 "$@" > "$work/bootchain-client.log" 2>&1; then exit 1; fi
            [[ ! -e $output ]]
            case $fault in
                journal) grep -Fq 'did not finish' "$work/bootchain-client.log" ;;
                *) grep -Fq 'The physical boot chain bytes, slot or GPT differ' "$work/bootchain-client.log" ;;
            esac
        fi
        if [[ $fault != journal ]]; then wait "$responder"; fi
        stop_bootchain_peer
    }
    for client in bash pwsh; do
        if [[ $client == pwsh ]] && ! command -v "$pwsh" >/dev/null; then continue; fi
        writer=${client/pwsh/ps}_shared_boot
        verify_bootchain "$client" "$work/$writer-install.jsonl" "$work/$client-verified.json" valid
        verify_bootchain "$client" "$work/$writer-restore.jsonl" "$work/$client-restored.json" valid
        verify_bootchain "$client" "$work/$writer-install.jsonl" "$work/$client-refused.json" nonce
        verify_bootchain "$client" "$work/$writer-install.jsonl" "$work/$client-refused.json" bytes
        verify_bootchain "$client" "$work/$writer-partial.jsonl" "$work/$client-refused.json" journal
    done
    printf 'Shared boot readback matched install and restore bytes and refused a changed challenge, changed child AVB and incomplete transfers.\n'
fi

# Use the original SDK client for the mutation commands on a loopback-only
# protocol peer. The fixture shortcut still handles discovery and getvars.
stock_fastboot=$(command -v fastboot || :)
if [[ -n $stock_fastboot ]] && command -v socat >/dev/null; then
    peer=$work/protocol
    mkdir "$peer"
    touch "$peer/boot-only"
    touch "$peer/erase-userdata"
    printf '%s\n' '["linux","uke_boot_state","boot_b","vbmeta_b"]' > "$peer/allowed.json"
    cat > "$peer/vars.json" <<'JSON'
{"product":"uke","is-userspace":"no","current-slot":"a","slot-count":"2","max-download-size":"0x06000000",
 "has-slot:linux":"no","has-slot:uke_boot_state":"no","partition-size:linux":"0xa00000000",
 "partition-size:uke_boot_state":"0x400000","partition-type:userdata":"f2fs","has-slot:userdata":"no",
 "has-slot:boot":"yes","has-slot:boot_b":"no","partition-size:boot_b":"0x6000000",
 "has-slot:vbmeta":"yes","has-slot:vbmeta_b":"no","partition-size:vbmeta_b":"0x2000"}
JSON
    server=
    stop_peer() {
        if [[ -n $server ]]; then kill "$server" 2>/dev/null || :; wait "$server" 2>/dev/null || :; fi
    }
    trap 'stop_peer; find "$work" -depth -delete' EXIT
    for _ in {1..10}; do
        port=$((30000 + RANDOM % 21000))
        socat -T12 "TCP4-LISTEN:$port,bind=127.0.0.1,nodelay,fork,reuseaddr"             "EXEC:bash $repo/tests/fastboot-tcp-peer.sh $peer" > "$peer/server.log" 2>&1 &
        server=$!
        sleep 0.1
        if kill -0 "$server" 2>/dev/null; then break; fi
        wait "$server" || :
        server=
    done
    [[ -n $server ]]
    export TEST_REAL_FASTBOOT=$stock_fastboot TEST_PROTOCOL_ENDPOINT=tcp:127.0.0.1:$port
    : > "$TEST_CALLS.writes"
    if ! printf 'WRITE FEDORA\n' | bash_write "$work/fresh" "$work/real-fastboot.jsonl" > "$peer/client.log" 2>&1; then
        tail -n 18 "$peer/client.log" >&2
        tail -n 15 "$peer/server.log" >&2
        exit 1
    fi
    printf 'linux 8589934592\nuke_boot_state 4194304\n' | cmp - "$peer/accepted.txt"
    grep -Ev '^(getvar:|download:)' "$peer/commands.txt" |
        cmp - <(printf 'flash:linux\nflash:uke_boot_state\n')
    printf 'ERASE ANDROID USERDATA\n' | bash_erase "$work/fresh" "$work/real-fastboot-erase.jsonl"
    printf 'WRITE SHARED BOOT\n' | bash_shared_boot "$work/fresh" "$work/real-fastboot-shared.jsonl" install
    grep -Ev '^(getvar:|download:)' "$peer/commands.txt" |
        cmp - <(printf 'flash:linux\nflash:uke_boot_state\nerase:userdata\nflash:boot_b\nflash:vbmeta_b\n')
    printf 'linux 8589934592\nuke_boot_state 4194304\nboot_b 100663296\nvbmeta_b 8192\n' | cmp - "$peer/accepted.txt"
    stop_peer
    server=
    printf 'The stock Fastboot TCP client accepted the reviewed Fedora writes, Android userdata erase and slot-specific boot writes.\n'
fi

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Send the reviewed and explicitly approved GPT transaction to the Senemos initramfs.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail() { printf '%s\n' "$*" >&2; exit 1; }
verify=false
port=
stage_archive=
write_stage=
clean_receipt=
boot_action=
if [[ ${1:-} == --verify-readback ]]; then
    [[ ( $# == 4 || $# == 6 || $# == 7 || $# == 8 ) && -f $2 && ! -L $2 ]] ||
        fail "Usage: ${0##*/} --verify-readback CAPTURE BUNDLE REVIEWED_SHA256 [--stage-payloads ZIP NEW_DIRECTORY | --write-fedora STAGED_DIRECTORY NEW_RECEIPT | --clean-android NEW_RECEIPT | --write-shared-boot STAGED_DIRECTORY ANDROID_BACKUP NEW_RECEIPT | --restore-shared-boot ANDROID_BACKUP NEW_RECEIPT]"

    verify=true
    capture=$2
    bundle=$3
    reviewed_sha=$4
    if [[ $# == 6 ]]; then
        [[ $5 == --clean-android && -n $6 && ! -e $6 && ! -L $6 && -d $(dirname -- "$6") ]] ||
            fail 'Choose a new Android userdata erase receipt.'
        clean_receipt=$6
    elif [[ $# == 8 ]]; then
        [[ $5 == --write-shared-boot && -d $6 && ! -L $6 && -d $7 && ! -L $7 &&
            -n $8 && ! -e $8 && ! -L $8 && -d $(dirname -- "$8") ]] ||
            fail 'Choose verified staging, an Android boot backup and a new transfer receipt.'
        boot_action=install
        shared_stage=$(realpath -e -- "$6")
        boot_backup=$(realpath -e -- "$7")
        boot_receipt=$8
    elif [[ $# == 7 ]]; then
        case $5 in
            --stage-payloads)
                [[ -f $6 && ! -L $6 && -n $7 ]] || fail 'Choose the reviewed ZIP and a new staging directory.'
                stage_archive=$6
                stage_destination=$7
                ;;
            --write-fedora)
                [[ -d $6 && ! -L $6 && -n $7 && ! -e $7 && ! -L $7 && -d $(dirname -- "$7") ]] ||
                    fail 'Choose the staged images and a new Fedora write receipt.'
                write_stage=$(realpath -e -- "$6")
                write_receipt=$7
                ;;
            --restore-shared-boot)
                [[ -d $6 && ! -L $6 && -n $7 && ! -e $7 && ! -L $7 && -d $(dirname -- "$7") ]] ||
                    fail 'Choose a verified Android boot backup and a new restore receipt.'
                boot_action=restore
                boot_backup=$(realpath -e -- "$6")
                boot_receipt=$7
                ;;
            *) fail 'Unknown readback operation.' ;;
        esac
    fi
else
    [[ ( $# == 3 || ( $# == 4 && $4 == --resume ) ) && -c $1 ]] ||
        fail "Usage: ${0##*/} SERIAL_DEVICE PARTITION_BUNDLE REVIEWED_BUNDLE_SHA256 [--resume]"
    port=$(realpath -e -- "$1")
    bundle=$2
    reviewed_sha=$3
fi
[[ -d $bundle && ${reviewed_sha,,} =~ ^[0-9a-f]{64}$ ]] || fail 'A reviewed GPT transaction bundle is required.'
bundle=$(realpath -e -- "$bundle")
[[ -f $bundle/partition-bundle.json && ! -L $bundle/partition-bundle.json &&
   -f $bundle/gpt-transaction.bin && ! -L $bundle/gpt-transaction.bin ]] ||
    fail 'A verified transaction bundle is required.'
work=$(mktemp -d)
tty_settings=
trap 'if [[ -n $tty_settings ]]; then stty -F "$port" "$tty_settings" 2>/dev/null || :; fi; find "$work" -depth -delete' EXIT
head -c 32769 -- "$bundle/partition-bundle.json" > "$work/manifest.json"
manifest_size=$(wc -c < "$work/manifest.json")
(( manifest_size <= 32768 )) || fail 'The transaction manifest is too large.'
digest() { sha256sum < "$1" | cut -d ' ' -f1; }
[[ $(digest "$work/manifest.json") == "${reviewed_sha,,}" ]] || fail 'The transaction bundle differs from the reviewed digest.'
plan=$(jq -ser '
    select(length==1) | .[0] |
    select(.schema==1 and .format=="uke-pc-partition-bundle" and
        .verified_on_regular_image==true and .requires_live_identity_binding==true and .applied_to_device==false) |
    select(.action=="setup" or .action=="restore-default") |
    select(.gpt_transaction_sha256 | type=="string" and test("^[0-9a-f]{64}$")) |
    [.action,.gpt_transaction_sha256] | @tsv
' "$work/manifest.json") || fail 'The transaction manifest is invalid.'
IFS=$'\t' read -r action packet_sha <<< "$plan"
max_bytes=$((3*(32768+3*4096)+192))
packet=$work/packet
head -c "$((max_bytes+1))" -- "$bundle/gpt-transaction.bin" > "$packet"
size=$(wc -c < "$packet")
(( size > 0 && size <= max_bytes )) && [[ $(digest "$packet") == "$packet_sha" ]] ||
    fail 'The transaction packet differs from the reviewed manifest.'
{
    IFS= read -r -n 32 version
    IFS= read -r -n 129 geometry
} < "$packet" || fail 'Cannot read the transaction header.'
[[ $version == 'UKE-GPT-APPLY 1' &&
   $geometry =~ ^(512|4096)\ ([1-9][0-9]{4,11})\ (setup|restore-default)\ ([0-9a-f]{64})$ &&
   ${BASH_REMATCH[3]} == "$action" ]] || fail 'The packet does not identify a fitted Uke UFS unit.'
sector=${BASH_REMATCH[1]} capacity=${BASH_REMATCH[2]} unit=${BASH_REMATCH[4]}
snapshot_size=$((32768 + 3*sector))
(( capacity <= 549755813888 && capacity % sector == 0 && capacity / sector >= 128 &&
   size == ${#version} + ${#geometry} + 2 + 3*snapshot_size )) || fail 'Invalid GPT packet geometry.'

validate_payload_plan() {
    local payload_plan_hash state_hash archive_hash
    payload_plan_hash=$(jq -er '
        .payload_plan_sha256 | select(type=="string" and test("^[a-f0-9]{64}$"))
    ' "$work/manifest.json") || fail 'A dual-boot setup requires a verified install payload plan.'
    state_hash=$(jq -er '
        .state_image_sha256 | select(type=="string" and test("^[a-f0-9]{64}$"))
    ' "$work/manifest.json") || fail 'The boot-state image digest is absent.'
    archive_hash=$(jq -er '.archive_sha256' "$work/manifest.json")
    [[ -f $bundle/payload-plan.json && ! -L $bundle/payload-plan.json &&
       -f $bundle/uke_boot_state.img && ! -L $bundle/uke_boot_state.img ]] ||
        fail 'The verified dual-boot payload plan or boot-state image is absent.'
    head -c 32769 -- "$bundle/payload-plan.json" > "$work/payload-plan.json"
    head -c 4194305 -- "$bundle/uke_boot_state.img" > "$work/uke_boot_state.img"
    (( $(wc -c < "$work/payload-plan.json") <= 32768 )) &&
        [[ $(digest "$work/payload-plan.json") == "$payload_plan_hash" &&
           $(wc -c < "$work/uke_boot_state.img") == 4194304 && $(digest "$work/uke_boot_state.img") == "$state_hash" ]] ||
        fail 'The payload plan or boot-state image differs from the reviewed bundle.'
    jq -se --arg state "$state_hash" --arg archive "$archive_hash" '
        length==1 and (.[0] |
            .schema==1 and .format=="uke-shared-fastboot-payload-plan" and
            .archive_sha256==$archive and .boot_state.source.sha256==$state and
            .requires_post_gpt_readback==true and .shared_boot.requires_installed_android_cohort==true)
    ' "$work/payload-plan.json" >/dev/null || fail 'The payload plan does not match the reviewed setup.'
}

if [[ -n $write_stage && $action != setup ]]; then fail 'Fedora writes require a reviewed dual-boot setup.'; fi
if [[ -n $boot_action && $action != setup ]]; then fail 'Shared boot transfers require the reviewed split layout.'; fi
if [[ $action == setup && ( -n $boot_action || -n $write_stage || -n $clean_receipt || $verify == false || $(jq -r '.payload_plan_sha256 // empty' "$work/manifest.json") ) ]]; then
    validate_payload_plan
fi

getvar() {
    local key=$1 response
    response=$(timeout 10 "$client" -s "$serial" getvar "$key" 2>&1) || return
    awk -v key="$key" '
        { sub(/^\(bootloader\) /, ""); sub(/\r$/, "") }
        index($0,key ":") == 1 { value=substr($0,length(key)+2); count++ }
        END {
            if (count != 1) exit 1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            print value
        }' <<< "$response"
}

verify_device() {
    local observed
    observed=$(timeout 10 "$client" devices) || return
    [[ $(awk '$2 == "fastboot" {print $1}' <<< "$observed") == "$serial" &&
       $(getvar product) == uke && $(getvar is-userspace) == no &&
       $(getvar unlocked) == yes && $(getvar slot-count) == 2 &&
       $(getvar snapshot-update-status) == none ]]
}

verify_capture() {
    local names offsets lengths index region total=0
    names=(protective_mbr primary_header primary_table backup_table backup_header)
    offsets=(0 "$sector" "$((2*sector))" "$((capacity-sector-16384))" "$((capacity-sector))")
    lengths=("$sector" "$sector" 16384 16384 "$sector")
    tail -c "$snapshot_size" -- "$packet" > "$work/target"
    head -c 65537 -- "$capture" > "$work/observed"
    {
        printf 'UKE-GPT-CAPTURE 1\n%s %s %s\n' "$sector" "$capacity" "$unit"
        for index in "${!names[@]}"; do
            region=$work/region
            dd if="$work/target" of="$region" bs="$sector" skip="$((total/sector))" \
                count="$((lengths[index]/sector))" status=none
            printf '%s %s %s %s\n' "${names[index]}" "${offsets[index]}" "${lengths[index]}" "$(digest "$region")"
            total=$((total+lengths[index]))
        done
        cat "$work/target"
    } > "$work/expected"
    cmp -s "$work/observed" "$work/expected" ||
        fail 'The post-write UFS capture differs from the reviewed target GPT or unit identity.'
}

verify_partition_size() {
    local label=$1 bytes=$2 actual
    actual=$(getvar "partition-size:$label") || fail "Fastboot did not report the reviewed $label partition."
    if [[ ! $actual =~ ^0[xX]0*([0-9a-fA-F]{1,12})$ ]] || (( 16#${BASH_REMATCH[1]} != bytes )); then
        fail "Fastboot reported a different capacity for $label."
    fi
}

check_shared_boot_inputs() {
    local file cohort_sha captured stamp expected_prefix prefix_bytes prefix_hash
    captured=$(digest "$work/observed")
    cohort_sha=$(jq -er '.shared_boot.receipt_sha256 | select(test("^[a-f0-9]{64}$"))' "$work/payload-plan.json")
    for file in receipt.json readback.txt; do
        [[ -f $boot_backup/$file && ! -L $boot_backup/$file ]] || fail 'The Android boot backup is missing.'
        head -c 8193 -- "$boot_backup/$file" > "$work/$file"
        (( $(wc -c < "$work/$file") <= 8192 )) || fail 'Unexpected Android boot backup record size.'
    done
    jq -ser --arg slot "$slot" --arg unit "$unit" --arg gpt "$captured" --arg cohort "$cohort_sha" \
        --arg stamp "$(digest "$work/readback.txt")" '
        def digest: type=="string" and test("^[a-f0-9]{64}$");
        select(length==1) | .[0] |
        select(.schema==1 and .format=="uke-installed-android-slot" and .image_prefixes_verified==true and
               .slot==$slot and .unit_identity_sha256==$unit and .gpt_capture_sha256==$gpt and
               .cohort_sha256==$cohort and .capture_sha256==$stamp and (.challenge|digest) and
               [.boot_chain[].role]==["boot","vbmeta","vbmeta_system"]) |
        .boot_chain[] |
        select(.member==(.role+".img") and (.sha256|digest) and
               (if .role=="boot" then .bytes==100663296 else
                (.bytes | type=="number" and .==floor and .>=4096 and .<=1048576 and .%4096==0) end)) |
        [.role,.bytes,.sha256] | @tsv
    ' "$work/receipt.json" > "$work/backup-inputs" || fail 'The Android boot backup belongs to a different installation or slot.'
    [[ $(wc -l < "$work/backup-inputs") == 3 ]] || fail 'The Android boot backup is incomplete.'
    stamp=$(jq -er '.challenge' "$work/receipt.json")
    [[ $(wc -l < "$work/readback.txt") == 23 &&
        $(head -2 "$work/readback.txt") == $'UKE-ANDROID-CAPTURE 2\n'"$slot $unit $stamp" &&
        $(tail -1 "$work/readback.txt") == 'END ANDROID2' ]] || fail 'The Android boot readback is incomplete.'
    tail -4 "$work/readback.txt" | head -3 | cmp -s - <(tr '\t' ' ' < "$work/backup-inputs") ||
        fail 'The Android boot backup hashes differ from the device readback.'
    if [[ $boot_action == restore ]]; then return; fi

    for file in staged-payloads.json shared-android-cohort.json; do
        [[ -f $shared_stage/$file && ! -L $shared_stage/$file ]] || fail 'The reviewed shared boot staging is missing.'
        head -c 32769 -- "$shared_stage/$file" > "$work/$file"
        (( $(wc -c < "$work/$file") <= 32768 )) || fail 'Unexpected shared boot staging record size.'
    done
    [[ $(digest "$work/shared-android-cohort.json") == "$cohort_sha" ]] ||
        fail 'The staged Android cohort differs from the reviewed release.'
    jq -ser --arg reviewed "${reviewed_sha,,}" --arg cohort "$cohort_sha" \
        --slurpfile manifest "$work/manifest.json" --slurpfile plan "$work/payload-plan.json" \
        --slurpfile inventory "$work/shared-android-cohort.json" '
        def digest: type=="string" and test("^[a-f0-9]{64}$");
        $manifest[0] as $bundle | $plan[0] as $payload | $inventory[0] as $android |
        select(length==1) | .[0] as $stage |
        select($stage.schema==1 and $stage.format=="uke-shared-payload-staging" and $stage.reviewed_bundle_sha256==$reviewed and
          $stage.payload_plan_sha256==$bundle.payload_plan_sha256 and $stage.archive_sha256==$bundle.archive_sha256 and
          $stage.receipt_sha256==$cohort and $stage.requires_post_gpt_readback==true and
          $stage.requires_installed_android_cohort==true and $android.schema_version==1 and
          $android.evidence_class=="source-built" and $android.boot_profile=="systemd-shared-v1") |
        [ $payload.shared_boot.images[] | .partition as $role | ("shared-"+$role+".img") as $file |
           select(.operation=="flash" and .source.kind=="zip-member" and .source.member==$file and
             (.source.sha256|digest) and .source.sha256==$android.images[$role+".img"] and
             .source.stored_bytes==$android.image_bytes[$role+".img"] and
             (if $role=="boot" then .source.stored_bytes==100663296 else
                 (.source.stored_bytes|type=="number" and .==floor and .>=256 and .<=8192) end)) |
           {phase:"shared-boot",partition:$role,member:$file,file:$file,sha256:.source.sha256,stored_bytes:.source.stored_bytes}
        ] as $expected |
        select(($expected|map(.partition)|sort)==["boot","vbmeta","vbmeta_system"] and
               ($expected|sort_by(.partition))==($stage.files|map(select(.phase=="shared-boot"))|sort_by(.partition))) |
        $expected[] | [.partition,.stored_bytes,.sha256] | @tsv
    ' "$work/staged-payloads.json" > "$work/shared-inputs" || fail 'The staged shared boot images differ from the reviewed plan.'
    [[ $(wc -l < "$work/shared-inputs") == 3 ]] || fail 'The staged shared boot images are incomplete.'
    expected_prefix=$(awk -F '\t' '$1=="vbmeta_system" {print $2" "$3}' "$work/shared-inputs")
    read -r prefix_bytes prefix_hash <<< "$expected_prefix"
    [[ $(sed -n '12p' "$work/readback.txt") == "vbmeta_system $prefix_bytes $prefix_hash" ]] ||
        fail 'The installed Android child does not match the signed shared boot.'
}

transfer_shared_boot() {
    local role bytes sha256 backup_sha fd handle target approval phrase index capacity input prefix
    local -a targets=() capacities=() handles=() hashes=()
    check_shared_boot_inputs
    input=$boot_backup prefix=
    if [[ $boot_action == install ]]; then input=$shared_stage prefix=shared-; fi
    for role in boot vbmeta vbmeta_system; do
        read -r capacity backup_sha < <(awk -v role="$role" '$1==role {print $2" "$3}' "$work/backup-inputs")
        [[ -f $boot_backup/$role.img && ! -L $boot_backup/$role.img &&
            $(stat -c %s -- "$boot_backup/$role.img") == "$capacity" &&
            $(digest "$boot_backup/$role.img") == "$backup_sha" ]] || fail "The Android backup differs for $role."
        target=${role}_$slot
        [[ $(getvar "has-slot:$role") == yes ]] || fail "Fastboot did not confirm the Android A/B role $role."
        verify_partition_size "$target" "$capacity"
        if [[ $boot_action == install ]]; then
            read -r bytes sha256 < <(awk -v role="$role" '$1==role {print $2" "$3}' "$work/shared-inputs")
        else
            bytes=$capacity sha256=$backup_sha
        fi
        [[ -f $input/$prefix$role.img && ! -L $input/$prefix$role.img ]] || fail "Missing selected $role image."
        exec {fd}< "$input/$prefix$role.img"
        handle=/proc/$$/fd/$fd
        [[ $bytes -le $capacity && $(stat -Lc %s -- "$handle") == "$bytes" &&
            $(digest "$handle") == "$sha256" ]] || fail "The selected image differs for $role."
        if [[ $role == vbmeta_system ]]; then
            exec {fd}<&-
            bytes=$capacity sha256=$backup_sha
        else
            targets+=("$target") capacities+=("$capacity") handles+=("$handle") hashes+=("$sha256")
        fi
        jq -nc --arg role "$role" --arg sha256 "$sha256" --argjson bytes "$bytes" \
            '{$role,$sha256,$bytes}' >> "$work/boot-chain.jsonl"
    done
    phrase='WRITE SHARED BOOT'
    if [[ $boot_action == restore ]]; then phrase='RESTORE ANDROID BOOT'; fi
    printf 'Fastboot yazma hedefleri: %s\n' "${targets[*]}"
    read -r -p "Onaylamak için $phrase yazın: " approval
    [[ $approval == "$phrase" ]] || fail 'Cancelled.'
    (set -o noclobber; jq -nc --arg action "$boot_action" --arg slot "$slot" --arg bundle "${reviewed_sha,,}" \
        --arg capture "$(digest "$work/observed")" --arg backup "$(digest "$work/receipt.json")" \
        --slurpfile boot_chain "$work/boot-chain.jsonl" '
        {schema:1,format:"uke-shared-boot-fastboot-write",$action,$slot,reviewed_bundle_sha256:$bundle,
         gpt_capture_sha256:$capture,android_backup_sha256:$backup,$boot_chain,event:"started"}
    ' > "$boot_receipt") || fail 'Could not create the shared boot transfer receipt.'
    for index in "${!targets[@]}"; do
        target=${targets[index]} handle=${handles[index]} sha256=${hashes[index]}
        verify_device && [[ $(getvar current-slot) == "$slot" && $(getvar "has-slot:${target%_*}") == yes ]] ||
            fail "The bootloader or slot changed before writing $target."
        verify_partition_size "$target" "${capacities[index]}"
        [[ $(digest "$handle") == "$sha256" ]] || fail "The selected image changed for $target."
        jq -nc --arg partition "$target" --arg sha256 "$sha256" '{event:"attempt",$partition,$sha256}' >> "$boot_receipt"
        sync -d -- "$boot_receipt"
        if ! timeout --foreground 300 "$client" -s "$serial" flash "$target" "$handle"; then
            jq -nc --arg partition "$target" '{event:"write_failed",$partition}' >> "$boot_receipt"
            sync -d -- "$boot_receipt"
            fail "Fastboot did not acknowledge $target. Use the verified Android boot backup before rebooting."
        fi
        jq -nc --arg partition "$target" --arg sha256 "$sha256" \
            '{event:"fastboot_acknowledged",$partition,$sha256,device_bytes_verified:false}' >> "$boot_receipt"
        sync -d -- "$boot_receipt"
    done
    verify_device && [[ $(getvar current-slot) == "$slot" ]] || fail 'The bootloader changed after the shared boot transfers.'
    printf '%s\n' '{"event":"transfers_complete","device_bytes_verified":false}' >> "$boot_receipt"
    sync -d -- "$boot_receipt"
    printf 'Fastboot açılış yazımlarını onayladı. Yazma kaydı: %s\n' "$boot_receipt"
}

clean_android() {
    local bytes=$1 approval
    if [[ $action == setup ]]; then
        jq -e --argjson bytes "$bytes" '
            .android_userdata == {partition:"userdata",operation:"recreate",filesystem:"f2fs",partition_bytes:$bytes}
        ' "$work/payload-plan.json" >/dev/null || fail 'The reviewed Android userdata operation is missing.'
    fi
    [[ $(getvar has-slot:userdata) == no ]] || fail 'Fastboot userdata must be unslotted.'
    printf 'Bu işlem Android userdata bölümündeki dosyaları ve uygulama verilerini siler.\n'
    read -r -p 'Yedekleri doğruladıktan sonra ERASE ANDROID USERDATA yazın: ' approval
    [[ $approval == 'ERASE ANDROID USERDATA' ]] || fail 'Cancelled.'
    verify_device && [[ $(getvar current-slot) == "$slot" && $(getvar has-slot:userdata) == no ]] ||
        fail 'The bootloader or Android userdata target changed before the erase.'
    verify_partition_size userdata "$bytes"
    (set -o noclobber; jq -nc --arg bundle "${reviewed_sha,,}" --arg capture "$(digest "$work/observed")" \
        --arg slot "$slot" --argjson bytes "$bytes" '
        {schema:1,format:"uke-android-userdata-erase",reviewed_bundle_sha256:$bundle,gpt_capture_sha256:$capture,
         partition:"userdata",partition_bytes:$bytes,active_slot:$slot,event:"erase_started"}
    ' > "$clean_receipt") || fail 'Could not create a new Android erase receipt.'
    sync -d -- "$clean_receipt"
    if ! timeout --foreground 300 "$client" -s "$serial" erase userdata >"$work/erase.log" 2>&1 ||
       ! grep -Eq "^Erasing[[:space:]]+'userdata'[[:space:]]+OKAY" "$work/erase.log"; then
        cat "$work/erase.log" >&2
        printf '%s\n' '{"event":"erase_not_acknowledged"}' >> "$clean_receipt"
        sync -d -- "$clean_receipt"
        fail 'Fastboot did not acknowledge erasing Android userdata.'
    fi
    printf '%s\n' '{"event":"fastboot_acknowledged","device_bytes_verified":false}' >> "$clean_receipt"
    sync -d -- "$clean_receipt"
    verify_device && [[ $(getvar current-slot) == "$slot" ]] || fail 'Lost the enrolled Uke after the erase.'
    printf 'Android userdata silindi. Yazma kaydı: %s\n' "$clean_receipt"
}

write_fedora() {
    local label file bytes sha capacity fd handle indexed
    local -a labels=() handles=() hashes=() capacities=()
    [[ -f $write_stage/staged-payloads.json && ! -L $write_stage/staged-payloads.json ]] ||
        fail 'The staged payload receipt is absent.'
    head -c 32769 -- "$write_stage/staged-payloads.json" > "$work/staged.json"
    (( $(wc -c < "$work/staged.json") <= 32768 )) || fail 'The staged payload receipt is too large.'
    jq -ser --arg reviewed "${reviewed_sha,,}" --slurpfile bundle "$work/manifest.json" --slurpfile plan "$work/payload-plan.json" '
        def digest: type=="string" and test("^[a-f0-9]{64}$");
        def bytes: type=="number" and .==floor and .>0;
        def asset($phase;$member;$file):
            {phase:$phase,partition,member:$member,file:$file,sha256:.source.sha256,
             stored_bytes:.source.stored_bytes};
        select(length==1) | .[0] as $staged | $bundle[0] as $b | $plan[0] as $p |
        select($staged.schema==1 and $staged.format=="uke-shared-payload-staging" and
               $staged.reviewed_bundle_sha256==$reviewed and $staged.payload_plan_sha256==$b.payload_plan_sha256 and
               $staged.archive_sha256==$b.archive_sha256 and $staged.requires_post_gpt_readback==true and
               $staged.requires_installed_android_cohort==true) |
        {linux:"userdata.img",linux_boot:"linux_boot.img",esp:"esp.img",fedora_rescue:"fedora_rescue.img",linux_swap:"linux_swap.img"} as $allowed |
        ($b.new_rows | map(select(.role as $role | $allowed|has($role)) | .role) | sort) as $roles |
        select(($p.fedora|map(.partition)|sort)==$roles and ($roles|index("linux"))!=null) |
        select($p.boot_state.partition=="uke_boot_state" and $p.boot_state.operation=="flash" and
               $p.boot_state.source.kind=="verified-bundle" and $p.boot_state.source.file=="uke_boot_state.img" and
               $p.boot_state.source.stored_bytes==4194304 and $p.boot_state.partition_bytes==4194304) |
        ([$p.fedora[] | .partition as $role | $allowed[$role] as $member |
            select(.operation=="flash" and
                   .partition_bytes==($b.new_rows[]|select(.role==$role).bytes) and
                   (if $role=="linux_swap" then
                        .source.kind=="verified-bundle" and .source.file==$member and
                        .source.stored_bytes==4096 and .partition_bytes>=1073741824
                    else .source.kind=="zip-member" and .source.member==$member and
                        (.source.expanded_bytes | bytes) and .source.expanded_bytes<=.partition_bytes end)) |
            asset("fedora";$member;(if $role=="linux" then "linux.img" else $member end))] +
         [$p.boot_state | asset("boot-state";.source.file;.source.file)]) as $expected |
        select(($expected|length)==(($roles|length)+1) and
               ($staged.files|map(select(.phase=="fedora" or .phase=="boot-state"))|sort_by(.partition))==
               ($expected|sort_by(.partition))) |
        $expected[] | .partition as $role |
        select((.sha256|digest) and (.stored_bytes|bytes and .<=17179869184)) |
        . + {partition_bytes:($b.new_rows[]|select(.role==$role).bytes)} |
        [.partition,.file,.stored_bytes,.sha256,.partition_bytes] | @tsv
    ' "$work/staged.json" > "$work/write-inputs" || fail 'The staged Fedora files differ from the reviewed partition layout.'
    [[ $(wc -l < "$work/write-inputs") == "$(jq -er '.fedora|length+1' "$work/payload-plan.json")" ]] ||
        fail 'A required Fedora image is absent.'
    while IFS=$'\t' read -r label file bytes sha capacity; do
        [[ -f $write_stage/$file && ! -L $write_stage/$file ]] || fail "Missing staged image for $label."
        exec {fd}< "$write_stage/$file"
        handle=/proc/$$/fd/$fd
        [[ $(stat -Lc %s -- "$handle") == "$bytes" && $(digest "$handle") == "$sha" ]] ||
            fail "The staged image differs for $label."
        [[ $(getvar "has-slot:$label") == no ]] || fail "Fastboot did not identify $label as an unslotted partition."
        verify_partition_size "$label" "$capacity"
        labels+=("$label")
        handles+=("$handle")
        hashes+=("$sha")
        capacities+=("$capacity")
    done < "$work/write-inputs"

    printf 'Fastboot yazma hedefleri: %s\n' "${labels[*]}"
    read -r -p 'Onaylamak için WRITE FEDORA yazın: ' approval
    [[ $approval == 'WRITE FEDORA' ]] || fail 'Cancelled.'
    verify_device && [[ $(getvar current-slot) == "$slot" ]] || fail 'The bootloader changed before writing.'
    (set -o noclobber; jq -nc --arg reviewed "${reviewed_sha,,}" --arg packet "$packet_sha" \
        --arg captured "$(digest "$work/observed")" --arg slot "$slot" '
        {schema:1,format:"uke-fedora-fastboot-write",reviewed_bundle_sha256:$reviewed,
         gpt_transaction_sha256:$packet,gpt_capture_sha256:$captured,active_slot:$slot,event:"started"}
    ' > "$write_receipt") || fail 'Could not create a new Fedora write receipt.'
    for indexed in "${!labels[@]}"; do
        label=${labels[indexed]}
        handle=${handles[indexed]}
        sha=${hashes[indexed]}
        verify_device && [[ $(getvar current-slot) == "$slot" && $(getvar "has-slot:$label") == no ]] ||
            fail "The bootloader or the target changed before writing $label."
        verify_partition_size "$label" "${capacities[indexed]}"
        [[ $(digest "$handle") == "$sha" ]] || fail "The staged image changed before writing $label."
        jq -nc --arg partition "$label" --arg sha256 "$sha" '{event:"attempt", $partition,$sha256}' >> "$write_receipt"
        sync -d -- "$write_receipt"
        if ! timeout --foreground 3600 "$client" -s "$serial" flash "$label" "$handle"; then
            jq -nc --arg partition "$label" '{event:"write_failed",$partition}' >> "$write_receipt"
            sync -d -- "$write_receipt"
            fail "Fastboot did not acknowledge the write to $label."
        fi
        jq -nc --arg partition "$label" --arg sha256 "$sha" \
            '{event:"fastboot_acknowledged",$partition,$sha256,device_bytes_verified:false}' >> "$write_receipt"
        sync -d -- "$write_receipt"
    done
    verify_device && [[ $(getvar current-slot) == "$slot" ]] ||
        fail 'The bootloader changed after the Fedora writes.'
    jq -nc '{event:"transfers_complete",device_bytes_verified:false}' >> "$write_receipt"
    sync -d -- "$write_receipt"
    printf 'Fastboot Fedora yazımlarını onayladı. Yazma kaydı: %s\n' "$write_receipt"
}

verify_fastboot() {
    local client serial slot rows label bytes
    client=${FASTBOOT:-fastboot}
    command -v "$client" >/dev/null || fail 'Install Fastboot or set FASTBOOT to the Uke Fastboot executable.'
    serial=$(jq -er '.serial | select(test("^[A-Za-z0-9._-]{1,128}$"))' "$work/manifest.json") ||
        fail 'Invalid enrolled Fastboot serial.'
    rows=$(jq -er --arg action "$action" '
        def row:
            (.role == .label) and
            (.role | IN("userdata","linux","uke_boot_state","linux_boot","esp","linux_swap","fedora_rescue")) and
            (.bytes | type == "number" and . == floor and . > 0 and . <= 549755813888);
        .new_rows | select(type == "array" and length <= 7 and all(.[]; row)) |
        ([.[].role]) as $roles |
        select(($roles | length) == ($roles | unique | length)) |
        select(if $action == "setup" then ("userdata" | IN($roles[])) and ("linux" | IN($roles[])) and
            any(.[]; .role == "uke_boot_state" and .bytes == 4194304) else $roles == ["userdata"] end) |
        .[] | [.label,.bytes] | @tsv
    ' "$work/manifest.json") || fail 'Invalid reviewed GPT partition list.'
    verify_device || fail 'Expected the enrolled unlocked Uke bootloader with no pending Android snapshot.'
    slot=$(getvar current-slot) || fail 'Fastboot did not provide the active slot.'
    [[ $slot == a || $slot == b ]] || fail 'Unexpected Fastboot slot.'
    while IFS=$'\t' read -r label bytes; do
        verify_partition_size "$label" "$bytes"
    done <<< "$rows"
    verify_device && [[ $(getvar current-slot) == "$slot" ]] || fail 'The bootloader or active slot changed during verification.'
    printf 'GPT okuması ve Fastboot bölüm boyutları doğrulandı (%s).\n' "$packet_sha"
    if [[ -n $clean_receipt ]]; then
        clean_android "$(awk -F '\t' '$1=="userdata" {print $2}' <<< "$rows")"
    fi
    if [[ -n $write_stage ]]; then write_fedora; fi
    if [[ -n $boot_action ]]; then transfer_shared_boot; fi
}

if [[ $verify == true ]]; then
    verify_capture
    verify_fastboot
    if [[ -n $stage_archive ]]; then
        here=$(cd -- "$(dirname -- "$0")" && pwd)
        bash "$here/stage-shared-payloads.sh" "$stage_archive" "$bundle" "$reviewed_sha" "$stage_destination"
    fi
    exit 0
fi

if [[ $action == setup ]]; then phrase='ERASE USERDATA'; else phrase='RESTORE DEFAULT'; fi
command=APPLY
if [[ $# == 4 ]]; then command=RESUME; fi
printf 'Bu işlem bölüm tablosunu değiştirir. Android userdata silinecektir.\n'
read -r -p "Yedekleri doğruladıktan sonra onay için $phrase yazın: " approval
[[ $approval == "$phrase" ]] || fail 'Cancelled.'

tty_settings=$(stty -F "$port" -g)
stty -F "$port" raw -echo clocal -crtscts
exec 3<> "$port"
printf '%s GPT1 %s %s\n%s\n' "$command" "$packet_sha" "$size" "$phrase" >&3
timeout 15 cat "$packet" >&3 || fail 'Transfer interrupted. Verify the tablet GPT before retrying.'
IFS= read -r -u 3 -t 180 -n 241 response ||
    fail 'No GPT result received. Verify the tablet GPT before retrying.'
exec 3>&-
if [[ $response != "OK GPT1 $packet_sha" ]]; then
    if [[ $response =~ ^ERR\ GPT1\ [[:print:]]{1,231}$ ]]; then fail "$response"; fi
    fail 'The tablet did not verify the exact GPT transaction.'
fi
printf 'GPT yazıldı ve iki kopya tablette doğrulandı (%s).\n' "$packet_sha"

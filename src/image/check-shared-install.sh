#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Read the saved installation checkpoint and its completed transfer records.
set -Eeuo pipefail
export LC_ALL=C
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# == 4 && -d $1 && $2 =~ ^[a-f0-9]{64}$ && $3 =~ ^[ab]$ ]] || exit 2
record=$1 archive_sha=$2 slot=$3 capture=$4
bundle=$record/gpt-bundle/partition-bundle.json
checkpoint=$record/install-checkpoint.json
digest() { sha256sum < "$1" | cut -d ' ' -f1; }
regular() { [[ -s $1 && -f $1 && ! -L $1 && $(stat -c %s -- "$1") -le $2 ]]; }
exists() { [[ -e $1 || -L $1 ]]; }
for file in "$bundle" "$checkpoint" "$record/request.json" "$record/receipt.json"; do
    regular "$file" 32768 || fail 'The saved installation checkpoint or request is incomplete.'
done
reviewed=$(digest "$bundle")
jq -es --arg hash "$reviewed" --arg archive "$archive_sha" --arg slot "$slot" \
    --arg request "$(digest "$record/request.json")" --arg receipt "$(digest "$record/receipt.json")" --slurpfile b "$bundle" '
    length==1 and ($b|length)==1 and ($b[0] as $bundle | .[0] as $saved |
    $saved.schema==1 and $saved.format=="uke-pc-install-checkpoint" and
    $saved.reviewed_bundle_sha256==$hash and $saved.slot==$slot and ($saved.can_reboot|type)=="boolean" and
    $saved.action==$bundle.action and $saved.serial==$bundle.serial and
    $bundle.schema==1 and $bundle.format=="uke-pc-partition-bundle" and
    $bundle.archive_sha256==$archive and $bundle.request_sha256==$request and $bundle.receipt_sha256==$receipt)
' "$checkpoint" >/dev/null || fail 'The saved plan, archive or Android slot no longer matches the installation checkpoint.'

fedora=$record/write-fedora.jsonl
erase=$record/erase-android.jsonl
boot=$record/write-boot.jsonl
backup=$record/android-boot
fedora_done=false erase_done=false boot_done=false backup_done=false started=false
for file in "$fedora" "$erase" "$boot"; do if exists "$file"; then started=true; fi; done
if [[ $capture != - ]]; then
    regular "$capture" 65536 || fail 'A fresh verified GPT capture is required after a restart.'
    capture_sha=$(digest "$capture")
    action=$(jq -er .action "$bundle")
    if [[ $action == setup ]]; then
        plan=$record/gpt-bundle/payload-plan.json
        regular "$plan" 32768 && [[ $(digest "$plan") == "$(jq -er .payload_plan_sha256 "$bundle")" ]] ||
            fail 'The saved Fedora and Android payload plan differs from the reviewed GPT.'
        if exists "$backup"; then
            [[ -d $backup && ! -L $backup ]] || fail 'Invalid Android backup directory.'
            regular "$backup/receipt.json" 32768 || fail 'Missing or invalid Android backup receipt.'
            jq -es --arg slot "$slot" --arg capture "$capture_sha" --slurpfile plan "$plan" '
                length==1 and (.[0] | .schema==1 and .format=="uke-installed-android-slot" and .slot==$slot and
                    .gpt_capture_sha256==$capture and .cohort_sha256==$plan[0].shared_boot.receipt_sha256 and
                    .image_prefixes_verified==true and (.boot_chain|map(.role))==["boot","vbmeta","vbmeta_system"])
            ' "$backup/receipt.json" >/dev/null || fail 'The saved Android boot backup does not match the current GPT and slot.'
            backup_done=true
        fi
        if exists "$fedora"; then
            [[ $backup_done == true ]] || fail 'The Fedora transfer requires a verified Android backup.'
            regular "$fedora" 32768 || fail 'Invalid Fedora transfer receipt.'
            jq -es --arg slot "$slot" --arg capture "$capture_sha" --arg reviewed "$reviewed" \
                --slurpfile bundle "$bundle" --slurpfile plan "$plan" '
                $plan[0] as $p | ($p.fedora + [$p.boot_state]) as $images | . as $events |
                length==(2+2*($images|length)) and .[0]=={schema:1,event:"started",format:"uke-fedora-fastboot-write",
                    reviewed_bundle_sha256:$reviewed,gpt_transaction_sha256:$bundle[0].gpt_transaction_sha256,
                    gpt_capture_sha256:$capture,active_slot:$slot} and
                all(range($images|length); . as $i | $images[$i] | {partition,sha256:.source.sha256} as $image |
                    $events[1+2*$i]==($image+{event:"attempt"}) and
                    $events[2+2*$i]==($image+{event:"fastboot_acknowledged",device_bytes_verified:false})) and
                .[-1]=={event:"transfers_complete",device_bytes_verified:false}
            ' "$fedora" >/dev/null || fail 'The previous Fedora transfer is incomplete or differs from this plan. Keep its journal.'
            fedora_done=true
        fi
    elif exists "$fedora" || exists "$boot"; then
        fail 'A stock restore cannot contain shared installation transfer receipts.'
    fi
    if exists "$erase"; then
        [[ $action == restore-default || $fedora_done == true ]] || fail 'Missing Fedora transfer before the userdata erase.'
        regular "$erase" 8192 || fail 'Invalid userdata erase receipt.'
        jq -es --arg slot "$slot" --arg capture "$capture_sha" --arg reviewed "$reviewed" --slurpfile bundle "$bundle" '
            length==2 and
            .[0]=={schema:1,event:"erase_started",format:"uke-android-userdata-erase",reviewed_bundle_sha256:$reviewed,
                gpt_capture_sha256:$capture,partition:"userdata",active_slot:$slot,
                partition_bytes:($bundle[0].new_rows[]|select(.role=="userdata").bytes)} and
            .[1]=={event:"fastboot_acknowledged",device_bytes_verified:false}
        ' "$erase" >/dev/null || fail 'The previous Android erase is incomplete or belongs to a different layout. Keep its journal.'
        erase_done=true
    fi
    if exists "$boot"; then
        [[ $backup_done == true && $erase_done == true ]] || fail 'The boot transfer requires the backup and erase receipts.'
        regular "$boot" 8192 || fail 'Invalid boot transfer receipt.'
        jq -es --arg slot "$slot" --arg capture "$capture_sha" --arg reviewed "$reviewed" \
               --arg backup "$(digest "$backup/receipt.json")" --slurpfile plan "$plan" --slurpfile saved "$backup/receipt.json" '
            ($plan[0].shared_boot.images | map(select(.partition=="boot" or .partition=="vbmeta") |
                {role:.partition,sha256:.source.sha256,bytes:.source.stored_bytes})) as $images |
            ($saved[0].boot_chain[] | select(.role=="vbmeta_system") | {role,sha256,bytes}) as $child |
            length==6 and .[0].schema==1 and .[0].format=="uke-shared-boot-fastboot-write" and
            .[0].event=="started" and .[0].action=="install" and .[0].slot==$slot and
            .[0].gpt_capture_sha256==$capture and .[0].reviewed_bundle_sha256==$reviewed and .[0].android_backup_sha256==$backup and
            .[0].boot_chain==($images+[$child]) and
            .[-1]=={event:"transfers_complete",device_bytes_verified:false}
        ' "$boot" >/dev/null || fail 'The previous shared boot transfer is incomplete or differs from this plan. Keep the original boot backup.'
        boot_done=true
    fi
fi
jq -n --arg reviewed "$reviewed" --argjson started "$started" --argjson fedora "$fedora_done" \
    --argjson erase "$erase_done" --argjson boot "$boot_done" --argjson backup "$backup_done" \
    --slurpfile c "$checkpoint" '{reviewed_bundle_sha256:$reviewed,can_reboot:$c[0].can_reboot,$started,$fedora,$erase,$boot,$backup}'

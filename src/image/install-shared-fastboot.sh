#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Run a reviewed setup or stock restore from the request made by install.sh.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ ( $# == 4 || ( $# == 5 && ( $5 == resume || $5 == resume-gpt ) ) ) && -f $1 && $2 =~ ^[a-f0-9]{64}$ && -d $3 ]] ||
    fail 'Usage: install-shared-fastboot.sh ZIP RELEASE_SHA256 REQUEST_DIR ORIGINAL_CAPTURE_OR_DASH [resume|resume-gpt]'

here=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=src/image/provisioning-usb.sh
source "$here/provisioning-usb.sh"
archive=$(realpath -e -- "$1")
archive_sha=$2
record=$(realpath -e -- "$3")
original=$4
resume=${5:-}
client=${FASTBOOT:-fastboot}
digest() { sha256sum < "$1" | cut -d ' ' -f1; }
[[ ! -L $record/.install.lock ]] || fail 'The installation lock must be a local file.'
exec {install_lock}>> "$record/.install.lock"
flock -n "$install_lock" || fail 'This installation is already running on the PC.'
[[ $(digest "$archive") == "$archive_sha" ]] || fail 'The ZIP differs from the requested release.'
command -v jq >/dev/null || fail 'Install jq to prepare the Android + Fedora layout.'
gpt_tool=$(bash "$here/plan-host-gpt.sh" "${UKE_GPT_TOOL:-auto}" - locate "$archive" "$archive_sha") ||
    fail 'The PC GPT tool could not be prepared.'
state_tool=-
action=$(jq -er '.action | select(.=="setup" or .=="restore-default")' "$record/request.json")
serial=$(jq -er --arg sha "$archive_sha" --arg request "$(digest "$record/request.json")" '
    select(.archive_sha256==$sha and .request_sha256==$request) |
    .serial | select(test("^[A-Za-z0-9._-]{1,128}$"))' "$record/receipt.json")
if [[ $action == setup ]]; then
    [[ $original == - ]] || fail 'A new installation captures its own stock GPT.'
    state_tool=${UKE_BOOT_STATE_TOOL:-bundled}
elif [[ -z $resume ]]; then
    # An independently imported GPT backup includes the UFS identity stamp.
    [[ -f $original/capture.json && -f $original/capture.bin ]] ||
        fail 'Choose the original capture directory containing capture.bin and capture.json.'
    original=$(realpath -e -- "$original")
fi

export UKE_EXPECTED_FASTBOOT_SERIAL=$serial
check_fastboot() {
    local devices
    devices=$(timeout 10 "$client" devices) || return
    [[ $(awk '$2=="fastboot" {print $1}' <<< "$devices") == "$serial" ]]
}
ensure_fastboot() {
    if ! check_fastboot; then
        read -r -p 'Tableti bootloader Fastboot ekranına alın, ardından Enter tuşuna basın. ' _
        check_fastboot || fail 'The enrolled Uke did not return to Fastboot.'
    fi
}
start_profile() {
    local usb_path tty deadline
    ensure_fastboot
    [[ $(fastboot_slot) == "$slot" ]] || fail 'The enrolled Android slot changed before starting the provisioning profile.'
    usb_path=$(uke_fastboot_usb_path "$serial") || usb_path=
    bash "$here/install.sh" --boot-profile "$1" "$archive" "$archive_sha"
    if [[ -n $usb_path ]]; then
        deadline=$((SECONDS+25))
        while ((SECONDS < deadline)); do
            if tty=$(uke_provisioning_tty "$usb_path") && [[ -c $tty && -r $tty && -w $tty ]]; then
                port=$tty
                printf 'Hazırlama profili için %s kullanılıyor.\n' "$port"
                return
            fi
            sleep 1
        done
    fi
    read -r -p 'Hazırlama profili açıldığında seri aygıtın yolunu girin (ör. /dev/ttyACM0): ' port
    [[ -c $port ]] || fail 'Select the tablet provisioning serial device.'
}
fastboot_slot() {
    local response
    response=$(timeout 10 "$client" -s "$serial" getvar current-slot 2>&1) || return
    awk '/^(\(bootloader\) )?current-slot:[[:space:]]*[ab][[:space:]]*$/ {
             sub(/^.*:[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); slot=$0; count++}
         END {if (count!=1) exit 1; print slot}' <<< "$response"
}

ensure_fastboot
slot=$(fastboot_slot)
bundle=$record/gpt-bundle
staged=$record/staged
attempt=$record
backup_done=false fedora_done=false erase_done=false boot_done=false
if [[ -n $resume ]]; then
    saved=$(bash "$here/check-shared-install.sh" "$record" "$archive_sha" "$slot" -)
    reviewed=$(jq -er .reviewed_bundle_sha256 <<< "$saved")
    can_reboot=$(jq -r .can_reboot <<< "$saved")
    if [[ $resume == resume-gpt && $(jq -r .started <<< "$saved") != false ]]; then
        fail 'A payload operation already started. Use --resume to verify the existing GPT.'
    fi
    attempt=$(mktemp -d "$record/resume.XXXXXXXX")
else
    can_reboot=true
    start_profile capture
    if [[ $action == setup ]]; then current=$record/original-gpt; else current=$record/before-restore; fi
    bash "$here/capture-gpt-serial.sh" "$port" "$gpt_tool" "$current"
    if [[ $action == setup ]]; then original=$current; fi
    bash "$here/plan-host-gpt.sh" "$gpt_tool" "$state_tool" bundle "$record" "$current" "$original" "$archive" "$bundle"
    reviewed=$(digest "$bundle/partition-bundle.json")
    jq -r '.new_rows[] | "  \(.label)  \(.bytes/1048576) MiB"' "$bundle/partition-bundle.json"
fi

if [[ $action == setup ]]; then
    if [[ -z $resume ]]; then bash "$here/stage-shared-payloads.sh" "$archive" "$bundle" "$reviewed" "$staged"; fi
    cohort=$staged/shared-android-cohort.json
    cohort_sha=$(digest "$cohort")
    # Match the installed Android release before changing the partition table.
    if [[ -z $resume ]]; then
        start_profile capture
        bash "$here/capture-android-slot.sh" "$port" "$current/capture.bin" "$(digest "$current/capture.bin")" \
            "$slot" "$cohort" "$cohort_sha" "$record/android-preflight.json"
    fi
elif [[ -z $resume ]]; then
    # A stock GPT with Android's super requires Android's original boot chain.
    # Use the corresponding completed setup before removing its Linux partitions.
    setup=$(dirname -- "$original")
    prior_bundle=$setup/gpt-bundle
    backup=$setup/android-boot
    if [[ -f $prior_bundle/partition-bundle.json && -f $backup/receipt.json ]]; then
        prior_sha=$(digest "$prior_bundle/partition-bundle.json")
        ensure_fastboot
        bash "$here/apply-gpt-serial.sh" --verify-readback "$current/capture.bin" "$prior_bundle" "$prior_sha" \
            --restore-shared-boot "$backup" "$record/restore-boot.jsonl"
        start_profile capture
        bash "$here/verify-bootchain-serial.sh" "$port" "$current/capture.bin" "$(digest "$current/capture.bin")" \
            "$record/restore-boot.jsonl" "$(digest "$record/restore-boot.jsonl")" "$record/restored-boot.json"
    else
        can_reboot=false
        printf '%s\n' 'Yalnızca stok GPT geri yüklenecek. Android açılış imajlarını yüklemek için tablet Fastboot ekranında kalacak.'
    fi
fi

if [[ -z $resume ]]; then
    checkpoint=$record/install-checkpoint.json
    (set -o noclobber; jq -n --arg action "$action" --arg serial "$serial" --arg slot "$slot" --arg hash "$reviewed" \
        --argjson can_reboot "$can_reboot" \
        '{schema:1,format:"uke-pc-install-checkpoint",$action,$serial,$slot,reviewed_bundle_sha256:$hash,$can_reboot}' > "$checkpoint") ||
        fail 'The installation checkpoint already exists or could not be saved.'
    sync -d -- "$checkpoint"
    start_profile write
    bash "$here/apply-gpt-serial.sh" "$port" "$bundle" "$reviewed"
elif [[ $resume == resume-gpt ]]; then
    start_profile write
    bash "$here/apply-gpt-serial.sh" "$port" "$bundle" "$reviewed" --resume
fi
start_profile capture
result=$attempt/applied-gpt
bash "$here/capture-gpt-serial.sh" "$port" "$gpt_tool" "$result"
capture=$result/capture.bin
capture_sha=$(digest "$capture")
ensure_fastboot
[[ $(fastboot_slot) == "$slot" ]] || fail 'The enrolled Android slot changed during the installation.'
readback=(bash "$here/apply-gpt-serial.sh" --verify-readback "$capture" "$bundle" "$reviewed")
"${readback[@]}"

if [[ -n $resume ]]; then
    resumed=$(bash "$here/check-shared-install.sh" "$record" "$archive_sha" "$slot" "$capture")
    read -r backup_done fedora_done erase_done boot_done < <(jq -r '[.backup,.fedora,.erase,.boot]|join(" ")' <<< "$resumed")
fi
if [[ $action == setup ]]; then
    backup=$record/android-boot
    if [[ $backup_done == false ]]; then
        start_profile capture
        bash "$here/capture-android-slot.sh" "$port" "$capture" "$capture_sha" "$slot" \
            "$cohort" "$cohort_sha" "$backup" --backup-boot-chain
    fi
    ensure_fastboot
    [[ $(fastboot_slot) == "$slot" ]] || fail 'The enrolled Android slot changed before the Fastboot transfers.'
    if [[ $fedora_done == false ]]; then "${readback[@]}" --write-fedora "$staged" "$record/write-fedora.jsonl"; fi
fi
if [[ $erase_done == false ]]; then "${readback[@]}" --clean-android "$record/erase-android.jsonl"; fi
if [[ $action == setup ]]; then
    transfer=$record/write-boot.jsonl
    if [[ $boot_done == false ]]; then "${readback[@]}" --write-shared-boot "$staged" "$backup" "$transfer"; fi
    start_profile capture
    bash "$here/verify-bootchain-serial.sh" "$port" "$capture" "$capture_sha" "$transfer" "$(digest "$transfer")" \
        "$attempt/verified-boot.json"
fi
ensure_fastboot
[[ $(fastboot_slot) == "$slot" ]] || fail 'The enrolled Android slot changed before reboot.'
printf 'Kurulum kayıtları ve yedekler %s dizininde.\n' "$record"
if [[ $can_reboot == true ]]; then
    if read -r -p 'Tableti normal açılışa yeniden başlatmak için REBOOT yazın. ' approval && [[ $approval == REBOOT ]]; then
        timeout 30 "$client" -s "$serial" reboot
    fi
fi

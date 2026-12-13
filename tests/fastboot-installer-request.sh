#!/usr/bin/env bash
# Check the Linux and PowerShell installer inputs without a target device.
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
if [[ -n ${RECOVERYCTL:-} ]]; then
    work=$(mktemp -d "$repo/.installer-request-test.XXXXXXXX")
    export URE_OPERATION_COORDINATOR=$work/coordinator
else
    work=$(mktemp -d)
fi
trap 'find "$work" -depth -delete' EXIT
export FASTBOOT=$work/fastboot TEST_LOG=$work/fastboot.log
cat > "$FASTBOOT" <<'MOCK'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$TEST_LOG"
if [[ $1 == devices ]]; then printf 'uke-fixture\tfastboot\n'; exit; fi
[[ $1 == -s && $2 == uke-fixture && $3 == getvar ]]
case "$4" in
    product) value=uke;;
    is-userspace) value=no;;
    slot-count) value=2;;
    snapshot-update-status) value=${TEST_SNAPSHOT:-none};;
    partition-size:userdata) value=${TEST_USERDATA:-0x00037D7700000};;
    partition-size:uke_boot_state) value=0x400000;;
    partition-size:linux) value=0xA00000000;;
    *) exit 1;;
esac
printf '%s: %s\n' "$4" "$value" >&2
MOCK
chmod 700 "$FASTBOOT"
printf 'archive fixture\n' > "$work/README"
write_sparse_root() {
    local blocks=$1
    printf '%b' "\\x3a\\xff\\x26\\xed\\x01\\x00\\x00\\x00\\x1c\\x00\\x0c\\x00\\x00\\x10\\x00\\x00${blocks}\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00"
    printf '%b' "\\xc3\\xca\\x00\\x00${blocks}\\x0c\\x00\\x00\\x00"
}
write_sparse_root '\x00\x00\x20\x00' > "$work/userdata.img"
write_sparse_root '\x00\x00\x02\x00' > "$work/linux_boot.img"
cp "$work/linux_boot.img" "$work/esp.img"
cp "$work/linux_boot.img" "$work/fedora_rescue.img"
(cd "$work"; zip -q fedora.zip README userdata.img linux_boot.img esp.img fedora_rescue.img)
(cd "$work"; zip -q missing-optional.zip userdata.img esp.img)
(cd "$work"; zip -q missing-esp.zip userdata.img)
write_sparse_root '\x00\x00\xa4\x00' > "$work/userdata.img"
(cd "$work"; zip -q large-fedora.zip userdata.img)
(cd "$work"; zip -q missing-root.zip README)
archive=$work/fedora.zip
digest=$(sha256sum < "$archive")
digest=${digest%% *}
large_digest=$(sha256sum < "$work/large-fedora.zip")
missing_digest=$(sha256sum < "$work/missing-root.zip")
missing_optional_digest=$(sha256sum < "$work/missing-optional.zip")

# Resolve a ZIP client on the planner's own filesystem, as in WSL.
host_arch=$(uname -m)
if [[ $host_arch == x86_64 || $host_arch == aarch64 ]]; then
    mkdir "$work/host-archive"
    member=uke-recoveryctl-linux-$host_arch
    printf '#!/bin/sh\nexit 0\n' > "$work/host-archive/$member"
    tool_hash=$(sha256sum < "$work/host-archive/$member")
    jq -n --arg arch "$host_arch" --arg member "$member" --arg sha "${tool_hash%% *}" \
        --argjson bytes "$(stat -c %s "$work/host-archive/$member")" \
        '{host_gpt_clients:{($arch):{member:$member,sha256:$sha,bytes:$bytes}}}' > "$work/host-archive/manifest.json"
    (cd "$work/host-archive"; zip -q "$work/host.zip" manifest.json "$member")
    host_digest=$(sha256sum < "$work/host.zip")
    resolve_host_tool() {
        UKE_GPT_WORK_DIRECTORY="$work/host-cache" bash "$repo/src/image/plan-host-gpt.sh" auto - locate "$work/host.zip" "$1"
    }
    cached=$(resolve_host_tool "${host_digest%% *}")
    [[ $cached == "$work/host-cache/tools/"* && -x $cached ]]
    cmp -- "$cached" "$work/host-archive/$member"
    [[ $(resolve_host_tool "${host_digest%% *}") == "$cached" ]]
    if resolve_host_tool "$digest" >/dev/null; then exit 1; fi
    chmod u+w "$cached"
    printf 'different bytes\n' > "$cached"
    if resolve_host_tool "${host_digest%% *}" >/dev/null; then exit 1; fi
fi

# The native integration branch uses a private sparse regular file only.
logical_sector=${TEST_GPT_SECTOR_SIZE:-512}
[[ $logical_sector == 512 || $logical_sector == 4096 ]]
userdata_start=32768
stock_sectors=$((0x37d7700000/logical_sector))
split_sectors=$((0x1000000000/logical_sector))
state_sectors=$((4194304/logical_sector))
linux_sectors=$((40*1024*1024*1024/logical_sector))
disk=$work/disposable-gpt.img
write_fixture_gpt() {
    local userdata_sectors=$1 state_start
    state_start=$((userdata_start+userdata_sectors))
    {
        printf 'label: gpt\nlabel-id: 02b88aee-a87f-4efd-800a-046a6b401a5f\nunit: sectors\n\n'
        printf 'start=2048, size=16384, uuid=2cb7b7dc-d9fb-4413-b59d-900d74739584, name=super\n'
        printf 'start=%s, size=%s, uuid=d0236c4e-aa53-477c-89d7-66a4dedd800a, name=userdata\n' "$userdata_start" "$userdata_sectors"
        if (( userdata_sectors == split_sectors )); then
            printf 'start=%s, size=%s, uuid=5d58e96d-6cd5-41b0-8089-e6ef94128a24, name=uke_boot_state\n' "$state_start" "$state_sectors"
            printf 'start=%s, size=%s, uuid=a7707d01-4a80-4cbe-86e8-da934ee55068, name=linux\n' "$((state_start+state_sectors))" "$linux_sectors"
        fi
    } | sfdisk --sector-size "$logical_sector" --no-reread --no-tell-kernel "$disk" >/dev/null
}
if [[ -n ${RECOVERYCTL:-} ]]; then
    truncate -s "$(((userdata_start+stock_sectors+2048)*logical_sector))" "$disk"
    write_fixture_gpt "$stock_sectors"
    case $(stat -f -c %t -- "$work") in
        ef53|9123683e|f2f52010|58465342) ;;
        *)
            # COPR workers can keep the entire build root on tmpfs. The
            # shipped client must reject a coordinator there. The same
            # fixture covers the full transaction on persistent PC storage.
            if "$RECOVERYCTL" gpt backup --image "$disk" --sector-size "$logical_sector" --profile fixture \
                --output "$work/original" > "$work/refusal.json" 2>&1; then
                echo 'The GPT client accepted a coordinator on unsupported storage.' >&2
                exit 1
            fi
            jq -e '.result=="error" and .error.code=="ownership-unavailable" and
                (.error.message | contains("accepted persistent"))' "$work/refusal.json" >/dev/null ||
                { cat "$work/refusal.json" >&2; exit 1; }
            [[ ! -e $work/original ]]
            echo "GPT $logical_sector-byte-sector fixture refused an unsupported coordinator filesystem."
            exit 0 ;;
    esac
    "$RECOVERYCTL" gpt backup --image "$disk" --sector-size "$logical_sector" --profile fixture --output "$work/original" \
        > "$work/gpt-backup.log" || { cat "$work/gpt-backup.log" >&2; exit 1; }
else
    mkdir "$work/original"
    for file in manifest.json partition-table.json SHA256SUMS; do
        printf 'Host-side preview fixture.\n' > "$work/original/$file"
    done
fi
stock_digest=$(sha256sum < "$work/original/manifest.json")
stock_digest=${stock_digest%% *}

assert_receipt() {
    local record=$1 capacity=$2 backup_digest=$3 request_hash
    request_hash=$(sha256sum < "$record/request.json")
    jq -e --arg zip "$digest" --arg hash "${request_hash%% *}" --arg backup "$backup_digest" --argjson capacity "$capacity" '
        .schema==1 and .format=="uke-fastboot-partition-request-receipt" and .serial=="uke-fixture" and
        .archive_sha256==$zip and .request_sha256==$hash and .stock_gpt_manifest_sha256==$backup and
        .observed_userdata_bytes==$capacity
    ' "$record/receipt.json" >/dev/null
}

exercise() {
    local host=$1 output=$work/$1 record
    shift
    mkdir -p "$output"/{setup,minimal,swap-only,restore,rejected}
    printf '2\n40960\ne\n512\n1024\n1024\n%s\n' "$output/setup" |
        "$@" "$archive" "$digest" > "$output/setup.log"
    record=("$output/setup/"uke-partition-request*)
    [[ ${#record[@]} == 1 && -f ${record[0]}/request.json ]] || { cat "$output/setup.log" >&2; return 1; }
    jq -e '
        .schema==1 and .format=="uke-android-fedora-request" and .action=="setup" and .advanced==false and
        .keep_userdata==true and .userdata_filesystem=="f2fs" and
        [.partitions[] | [.role,.size,.unit,.filesystem]]==[
          ["linux","40960","MiB","ext4"],["esp","512","MiB","fat32"],["linux_boot","512","MiB","ext4"],["linux_swap","1024","MiB","linux-swap"],
          ["fedora_rescue","1024","MiB","raw"]]
    ' "${record[0]}/request.json" >/dev/null
    assert_receipt "${record[0]}" "$((0x37d7700000))" ''

    missing_esp_digest=$(sha256sum < "$work/missing-esp.zip")
    if printf '2\n40960\n\n%s\n' "$output/rejected" |
        "$@" "$work/missing-esp.zip" "${missing_esp_digest%% *}" > "$output/missing-esp.log" 2>&1; then exit 1; fi
    printf '2\n40960\n\n%s\n' "$output/minimal" |
        "$@" "$work/missing-optional.zip" "${missing_optional_digest%% *}" > "$output/minimal.log"
    record=("$output/minimal/"uke-partition-request*)
    [[ ${#record[@]} == 1 && -f ${record[0]}/request.json ]] || { cat "$output/minimal.log" >&2; return 1; }
    jq -e '.action=="setup" and [.partitions[].role]==["linux","esp"]' "${record[0]}/request.json" >/dev/null
    grep -Fq 'uke_boot_state: 4 MiB' "$output/minimal.log"

    printf '3\n%s\n%s\n' "$work/original" "$output/restore" |
        TEST_USERDATA=0x1000000000 "$@" "$archive" "$digest" > "$output/restore.log"
    record=("$output/restore/"uke-partition-request*)
    [[ ${#record[@]} == 1 && -f ${record[0]}/request.json ]] || { cat "$output/restore.log" >&2; return 1; }
    jq -e '.action=="restore-default" and .partitions==[]' "${record[0]}/request.json" >/dev/null
    assert_receipt "${record[0]}" "$((0x1000000000))" "$stock_digest"

    if printf '2\n43000\n\n\n\n\n%s\n' "$output/rejected" |
        TEST_USERDATA=0x1a767fb000 "$@" "$archive" "$digest" > "$output/rejected-capacity.log" 2>&1; then
        printf '%s accepted an over-allocated smaller device\n' "$host" >&2; exit 1
    fi
    if printf '2\n' | TEST_SNAPSHOT=merging "$@" "$archive" "$digest" > "$output/rejected-snapshot.log" 2>&1; then
        printf '%s accepted a pending snapshot\n' "$host" >&2; exit 1
    fi
    if printf '2\n40960\n\n\n\n\n%s\n' "$output/rejected" |
        "$@" "$work/large-fedora.zip" "${large_digest%% *}" > "$output/rejected-root-size.log" 2>&1; then
        printf '%s accepted a partition smaller than the expanded Fedora root\n' "$host" >&2; exit 1
    fi
    grep -Fq '41984' "$output/rejected-root-size.log"
    if printf '2\n40960\n\n\n\n\n%s\n' "$output/rejected" |
        "$@" "$work/missing-root.zip" "${missing_digest%% *}" > "$output/rejected-missing-root.log" 2>&1; then
        printf '%s accepted a ZIP without the Fedora root image\n' "$host" >&2; exit 1
    fi
    printf '2\n40960\nE\n1024\n%s\n' "$output/swap-only" |
        "$@" "$work/missing-optional.zip" "${missing_optional_digest%% *}" > "$output/swap-only.log"
    record=("$output/swap-only/"uke-partition-request*)
    [[ ${#record[@]} == 1 && -f ${record[0]}/request.json ]] || { cat "$output/swap-only.log" >&2; return 1; }
    jq -e '.action=="setup" and [.partitions[].role]==["linux","esp","linux_swap"]' "${record[0]}/request.json" >/dev/null
    if grep -Eq 'Ayrı /boot|isteğe bağlı EFI|Fedora kurtarma' "$output/swap-only.log"; then
        printf '%s displayed a partition without its image\n' "$host" >&2; exit 1
    fi
    [[ -z $(find "$output/rejected" -mindepth 1 -print -quit) ]]
    printf '%s request, restore preview and refusal fixtures passed\n' "$host"
}

exercise bash bash "$repo/configs/images/rawhide-fastboot/install.sh"
pwsh=${PWSH:-pwsh}
if command -v "$pwsh" >/dev/null; then
    exercise powershell "$pwsh" -NoLogo -NoProfile -File "$repo/configs/images/rawhide-fastboot/install.ps1"
fi

if [[ -n ${RECOVERYCTL:-} ]]; then
    fixture_gpt_hash() {
        local image=${1:-$disk}
        local sectors=$(( $(stat -c %s "$image") / logical_sector ))
        {
            dd if="$image" bs="$logical_sector" count=34 status=none
            dd if="$image" bs="$logical_sector" skip="$((sectors-33))" count=33 status=none
        } | sha256sum
    }
    exercise_writer() {
        local bundle=$1 image=$work/writer.raw interrupted=$work/interrupted.raw packet sha before stock path name offset
        packet=$bundle/gpt-transaction.bin
        sha=$(jq -er .gpt_transaction_sha256 "$bundle/partition-bundle.json")
        cp --sparse=always --reflink=auto "$disk" "$image"
        printf 'protected filesystem bytes\n' > "$work/payload"
        dd if="$work/payload" of="$image" bs="$logical_sector" seek=2048 conv=notrunc status=none
        "$RECOVERYCTL" gpt backup --image "$image" --sector-size "$logical_sector" --profile fixture \
            --output "$work/writer-original" >/dev/null
        before=$(fixture_gpt_hash "$image")

        if "$GPT_APPLY_FIXTURE" "$image" "$packet" "$sha" 'NO'; then
            printf '%s\n' 'The writer accepted an incorrect destructive confirmation.' >&2; exit 1
        fi
        if "$GPT_APPLY_FIXTURE" "$image" "$packet" "$(printf '0%.0s' {1..64})" 'ERASE USERDATA'; then
            printf '%s\n' 'The writer accepted an incorrect transaction digest.' >&2; exit 1
        fi
        [[ $(fixture_gpt_hash "$image") == "$before" ]]

        cp --sparse=always --reflink=auto "$image" "$interrupted"
        if "$GPT_APPLY_FIXTURE" "$interrupted" "$packet" "$sha" 'ERASE USERDATA' 1; then
            printf '%s\n' 'The interruption fixture did not stop after its first write.' >&2; exit 1
        fi
        dd if="$interrupted" bs="$logical_sector" skip=2 count="$((16384/logical_sector))" status=none |
            cmp - "$work/writer-original/primary_table.bin"
        if "$GPT_APPLY_FIXTURE" "$interrupted" "$packet" "$sha" 'ERASE USERDATA'; then
            printf '%s\n' 'The writer implicitly retried an interrupted transaction.' >&2; exit 1
        fi
        "$GPT_APPLY_FIXTURE" "$interrupted" "$packet" "$sha" 'ERASE USERDATA' RESUME

        if "$GPT_APPLY_FIXTURE" "$image" "$packet" "$sha" 'ERASE USERDATA' 3; then
            printf '%s\n' 'The interruption fixture did not stop after its third write.' >&2; exit 1
        fi
        "$GPT_APPLY_FIXTURE" "$image" "$packet" "$sha" 'ERASE USERDATA' RESUME
        [[ $(fixture_gpt_hash "$image") == "$(fixture_gpt_hash "$interrupted")" ]]
        offset=$(jq -er '.replacement[] | select(.name=="backup_table").offset' "$bundle/partition-bundle.json")
        printf '\377' | dd of="$interrupted" bs=1 seek="$offset" conv=notrunc status=none
        if "$GPT_APPLY_FIXTURE" "$interrupted" "$packet" "$sha" 'ERASE USERDATA' RESUME; then
            printf '%s\n' 'The writer resumed an unknown partial GPT state.' >&2; exit 1
        fi
        "$RECOVERYCTL" gpt backup --image "$image" --sector-size "$logical_sector" --profile fixture \
            --output "$work/writer-current" >/dev/null
        jq -e '.healthy and .copies_match and any(.partitions[]; .label=="linux") and
               any(.partitions[]; .label=="uke_boot_state" and .bytes==4194304)' \
            "$work/writer-current/partition-table.json" >/dev/null
        # Recompute valid GPT checksums after changing a factory record.
        cp --sparse=always --reflink=auto "$image" "$work/modified-super.raw"
        sfdisk --sector-size "$logical_sector" --no-reread --no-tell-kernel --part-label \
            "$work/modified-super.raw" 1 changed-super >/dev/null
        "$RECOVERYCTL" gpt backup --image "$work/modified-super.raw" --sector-size "$logical_sector" --profile fixture \
            --output "$work/writer-modified-super" >/dev/null
        {
            head -n 2 "$packet"
            for path in "$work/writer-original" "$work/writer-original" "$work/writer-modified-super"; do
                for name in protective_mbr primary_header primary_table backup_table backup_header; do
                    cat "$path/$name.bin"
                done
            done
        } > "$work/modified-transaction.bin"
        sha=$(sha256sum < "$work/modified-transaction.bin")
        if "$GPT_APPLY_FIXTURE" "$disk" "$work/modified-transaction.bin" "${sha%% *}" 'ERASE USERDATA' 2> "$work/modified-refusal"; then
            printf '%s\n' 'The writer accepted a changed factory GPT record.' >&2; exit 1
        fi
        grep -Fq 'A protected GPT partition or reserved slot changed' "$work/modified-refusal"
        [[ $(fixture_gpt_hash "$disk") == "$before" ]]

        mkdir "$work/writer-restore-request"
        cp "${restore[0]}/request.json" "$work/writer-restore-request/"
        stock=$(sha256sum < "$work/writer-original/manifest.json")
        jq --arg original "${stock%% *}" --slurpfile table "$work/writer-current/partition-table.json" '
            .stock_gpt_manifest_sha256=$original |
            .observed_userdata_bytes=($table[0].partitions[] | select(.label=="userdata").bytes)
        ' "${restore[0]}/receipt.json" > "$work/writer-restore-request/receipt.json"
        bash "$repo/src/image/prepare-fastboot-gpt.sh" "$RECOVERYCTL" - "$work/writer-restore-request" \
            "$work/writer-current" "$work/writer-original" "$archive" "$work/writer-restore"
        sha=$(jq -er .gpt_transaction_sha256 "$work/writer-restore/partition-bundle.json")
        "$GPT_APPLY_FIXTURE" "$image" "$work/writer-restore/gpt-transaction.bin" "$sha" 'RESTORE DEFAULT'
        [[ $(fixture_gpt_hash "$image") == "$before" ]]
        dd if="$image" bs="$logical_sector" skip=2048 count=1 status=none |
            head -c "$(stat -c %s "$work/payload")" | cmp - "$work/payload"
        printf '%s\n' "GPT writer, exact stock restoration and explicit checkpoint resume passed with $logical_sector-byte sectors."
    }
    plan_with_receipt() {
        local request_dir=$1 output=$2
        shift 2
        "$RECOVERYCTL" dualboot plan "$request_dir/request.json" --installer-receipt "$request_dir/receipt.json" \
            --original-gpt "$work/original" --image "$disk" --sector-size "$logical_sector" --profile fixture --output "$output" "$@" \
            > "$output.log"
    }
    sha_args=(--archive-sha256 "$digest" --bootloader-serial uke-fixture)
    setup=("$work/bash/setup/"uke-partition-request*)
    minimal=("$work/bash/minimal/"uke-partition-request*)
    restore=("$work/bash/restore/"uke-partition-request*)
    before=$(fixture_gpt_hash)
    plan_with_receipt "${setup[0]}" "$work/setup-plan.json" "${sha_args[@]}" || { cat "$work/setup-plan.json.log" >&2; exit 1; }
    jq -e '.read_only and (.executable|not) and .boot_registration.schema==1 and
           .installer_receipt.serial=="uke-fixture" and
           any(.commands[]; .role=="linux" and .operation=="install-fedora-root" and .archive_member=="userdata.img") and
           any(.new_rows[]; .role=="uke_boot_state" and .bytes==4194304)' "$work/setup-plan.json" >/dev/null
    plan_with_receipt "${minimal[0]}" "$work/minimal-plan.json" --archive-sha256 "${missing_optional_digest%% *}" --bootloader-serial uke-fixture
    jq -e '([.new_rows[].role] | sort)==["esp","linux","uke_boot_state","userdata"] and
           any(.new_rows[]; .role=="uke_boot_state" and .bytes==4194304)' "$work/minimal-plan.json" >/dev/null
    if [[ -n ${BOOT_STATE_IMAGE_TOOL:-} ]]; then
        prepare() {
            bash "$repo/src/image/prepare-fastboot-gpt.sh" "$RECOVERYCTL" "$BOOT_STATE_IMAGE_TOOL" "$@"
        }
        prepare "${minimal[0]}" "$work/original" "$work/original" "$work/missing-optional.zip" "$work/setup-bundle"
        (cd "$work/setup-bundle"; sha256sum -c --strict --quiet SHA256SUMS)
        jq -e '.action=="setup" and .confirmation_phrase=="ERASE USERDATA" and
               .verified_on_regular_image and .requires_live_identity_binding and (.applied_to_device|not) and
               (.state_image_sha256|test("^[a-f0-9]{64}$")) and
               ([.new_rows[].role] | sort)==["linux","uke_boot_state","userdata"]' \
            "$work/setup-bundle/partition-bundle.json" >/dev/null
        [[ $(stat -c %s "$work/setup-bundle/uke_boot_state.img") == 4194304 ]]
        if prepare "${minimal[0]}" "$work/original" "$work/original" "$archive" "$work/mismatched-bundle"; then
            printf '%s\n' 'GPT export accepted an unrelated ZIP.' >&2; exit 1
        fi
        cp -a "$work/original" "$work/corrupted-backup"
        printf 'corrupt' | dd of="$work/corrupted-backup/backup_table.bin" conv=notrunc status=none
        if prepare "${minimal[0]}" "$work/corrupted-backup" "$work/original" "$work/missing-optional.zip" "$work/corrupted-bundle"; then
            printf '%s\n' 'GPT export accepted a corrupted backup GPT.' >&2; exit 1
        fi
        [[ ! -e $work/mismatched-bundle && ! -e $work/corrupted-bundle ]]
        if [[ -n ${GPT_APPLY_FIXTURE:-} ]]; then exercise_writer "$work/setup-bundle"; fi
    fi
    if plan_with_receipt "${setup[0]}" "$work/wrong-zip.json" --archive-sha256 "$(printf '0%.0s' {1..64})" --bootloader-serial uke-fixture 2>/dev/null; then
        printf '%s\n' 'Native planner accepted a different ZIP.' >&2; exit 1
    fi
    if plan_with_receipt "${setup[0]}" "$work/wrong-serial.json" --archive-sha256 "$digest" --bootloader-serial another-device; then
        printf '%s\n' 'Native planner accepted a different bootloader serial.' >&2; exit 1
    fi
    cp "${setup[0]}/receipt.json" "$work/setup-receipt.json"
    jq '.observed_userdata_bytes -= 1048576' "$work/setup-receipt.json" > "${setup[0]}/receipt.json"
    if plan_with_receipt "${setup[0]}" "$work/wrong-capacity.json" "${sha_args[@]}"; then
        printf '%s\n' 'Native planner accepted a different userdata capacity.' >&2; exit 1
    fi
    mv "$work/setup-receipt.json" "${setup[0]}/receipt.json"
    printf ' \n' >> "${setup[0]}/request.json"
    if plan_with_receipt "${setup[0]}" "$work/changed-request.json" "${sha_args[@]}" 2>/dev/null; then
        printf '%s\n' 'Native planner accepted changed request bytes.' >&2; exit 1
    fi
    if plan_with_receipt "${restore[0]}" "$work/stale-restore.json" "${sha_args[@]}" 2>/dev/null; then
        printf '%s\n' 'Native planner accepted a split-layout receipt against stock GPT.' >&2; exit 1
    fi
    [[ $(fixture_gpt_hash) == "$before" ]]
    write_fixture_gpt "$split_sectors"
    before=$(fixture_gpt_hash)
    plan_with_receipt "${restore[0]}" "$work/restore-plan.json" "${sha_args[@]}" || { cat "$work/restore-plan.json.log" >&2; exit 1; }
    jq -e --argjson stock_bytes "$((stock_sectors*logical_sector))" '.read_only and (.executable|not) and
        .request.action=="restore-default" and (.new_rows|length)==1 and .new_rows[0].label=="userdata" and
        .new_rows[0].bytes==$stock_bytes' "$work/restore-plan.json" >/dev/null
    if [[ -n ${BOOT_STATE_IMAGE_TOOL:-} ]]; then
        "$RECOVERYCTL" gpt backup --image "$disk" --sector-size "$logical_sector" --profile fixture --output "$work/current" > /dev/null
        bash "$repo/src/image/prepare-fastboot-gpt.sh" "$RECOVERYCTL" - "${restore[0]}" \
            "$work/current" "$work/original" "$archive" "$work/restore-bundle"
        (cd "$work/restore-bundle"; sha256sum -c --strict --quiet SHA256SUMS)
        jq -e '.action=="restore-default" and .confirmation_phrase=="RESTORE DEFAULT" and
               .verified_on_regular_image and (.applied_to_device|not) and .state_image_sha256==null' \
            "$work/restore-bundle/partition-bundle.json" >/dev/null
        for file in "$work/restore-bundle/replacement/"*.bin; do cmp "$file" "$work/original/${file##*/}"; done
        [[ ! -e $work/restore-bundle/uke_boot_state.img ]]
        printf '%s\n' "GPT bundle setup and exact stock restoration passed with $logical_sector-byte sectors."
    fi
    [[ $(fixture_gpt_hash) == "$before" ]]
    printf '%s\n' 'Native GPT preview, exact request binding and matching original-backup restore preview passed'
fi
if grep -Eq ' (update|flash|erase|reboot)( |$)' "$TEST_LOG"; then
    printf '%s\n' 'A partition preview invoked a mutating Fastboot command.' >&2
    exit 1
fi

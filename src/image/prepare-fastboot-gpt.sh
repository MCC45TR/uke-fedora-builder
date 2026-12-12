#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Export an exact GPT transaction from captured metadata into PC files.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'GPT preparation refused. %s\n' "$1" >&2; exit 1; }
[[ $# == 7 ]] || fail "Usage: ${0##*/} GPT_TOOL BOOT_STATE_TOOL_OR_DASH REQUEST_DIR CURRENT_GPT ORIGINAL_GPT FEDORA_ZIP NEW_OUTPUT_DIR"
gpt_tool=$(realpath -e -- "$1")
here=$(cd -- "$(dirname -- "$0")" && pwd)
state_tool=$2
request_dir=$(realpath -e -- "$3")
current=$(realpath -e -- "$4")
original=$(realpath -e -- "$5")
archive=$(realpath -e -- "$6")
[[ ! -e $7 && ! -L $7 && -f $archive && -x $gpt_tool ]]
out=$(realpath -m -- "$7")
work=$(mktemp -d -- "${out}.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
export URE_OPERATION_COORDINATOR=$work/coordinator
digest() { sha256sum < "$1" | cut -d ' ' -f 1; }

run_gpt() {
    if "$gpt_tool" "$@" > "$work/gpt-result.json"; then return; fi
    local message
    message=$(jq -er '.error.message | strings' "$work/gpt-result.json" 2>/dev/null) || message='GPT tool failed.'
    fail "$message"
}

# Seal the input files in a private workspace before parsing or replay.
mkdir "$work/result"
result=$work/result
for file in request.json receipt.json; do
    [[ -f $request_dir/$file && ! -L $request_dir/$file && $(stat -c %s "$request_dir/$file") -le 65536 ]]
    install -m600 -- "$request_dir/$file" "$result/$file"
done
request=$result/request.json
receipt=$result/receipt.json
action=$(jq -ser '
    select(length==1) | .[0] | select(.schema==1 and .format=="uke-android-fedora-request") |
    .action | select(.=="setup" or .=="restore-default")
' "$request")
serial=$(jq -ser --arg request "$(digest "$request")" '
    select(length==1) | .[0] | select(.schema==1 and .format=="uke-fastboot-partition-request-receipt" and
        .request_sha256==$request and (.archive_sha256|test("^[a-f0-9]{64}$"))) |
    .serial | select(test("^[A-Za-z0-9_.:-]{1,128}$"))
' "$receipt")
archive_hash=$(jq -er .archive_sha256 "$receipt")
[[ $(digest "$archive") == "$archive_hash" ]] || fail 'The selected ZIP differs from the request.'

snapshot() {
    local source=$1 target=$2 name
    mkdir -m700 "$target"
    for name in manifest.json partition-table.json SHA256SUMS protective_mbr.bin primary_header.bin primary_table.bin backup_header.bin backup_table.bin; do
        [[ -f $source/$name && ! -L $source/$name && $(stat -c %s "$source/$name") -le 4194304 ]]
        install -m600 -- "$source/$name" "$target/$name"
    done
    run_gpt gpt verify "$target"
}
verify_serial_capture() {
    local source=$1 target=$2 name
    [[ -f $source/capture.json && ! -L $source/capture.json && $(stat -c %s "$source/capture.json") -le 16384 &&
       -f $source/capture.bin && ! -L $source/capture.bin && $(stat -c %s "$source/capture.bin") -le 65536 ]] ||
        fail 'Serial capture metadata is incomplete.'
    mkdir "$target"
    install -m600 -- "$source/capture.json" "$source/capture.bin" "$target/"
    snapshot "$source/gpt" "$target/gpt"
    jq -e --arg capture "$(digest "$target/capture.bin")" --arg gpt "$(digest "$target/gpt/manifest.json")" '
       .schema==1 and .format=="uke-provision-gpt-capture" and .capture_sha256==$capture and .gpt_manifest_sha256==$gpt and
       (.unit_identity_sha256|test("^[a-f0-9]{64}$"))
    ' "$target/capture.json" >/dev/null || fail 'The capture lacks verified UFS identity or backup digests.'
    bash "$here/import-gpt-capture.sh" "$gpt_tool" "$target/capture.bin" "$target.reimport"
    jq -en --slurpfile a "$target/capture.json" --slurpfile b "$target.reimport/capture.json" '
        ($a[0]|[.unit_identity_sha256,.disk_bytes,.logical_sector_bytes])==
        ($b[0]|[.unit_identity_sha256,.disk_bytes,.logical_sector_bytes])
    ' >/dev/null || fail 'Serial capture bytes carry a different UFS identity or geometry.'
    for name in partition-table.json protective_mbr.bin primary_header.bin primary_table.bin backup_header.bin backup_table.bin; do
        cmp -s -- "$target/gpt/$name" "$target.reimport/gpt/$name" || fail 'Serial capture bytes differ from the GPT backup.'
    done
}
capture_unit=-
if [[ -e $current/capture.json || -e $original/capture.json ]]; then
    verify_serial_capture "$current" "$work/current-capture"
    verify_serial_capture "$original" "$work/original-capture"
    capture_unit=$(jq -er .unit_identity_sha256 "$work/current-capture/capture.json")
    [[ $capture_unit == "$(jq -er .unit_identity_sha256 "$work/original-capture/capture.json")" ]] ||
        fail 'The two serial captures identify different UFS devices.'
    for name in current original; do
        install -m600 "$work/$name-capture/capture."{json,bin} "$result/"
        mv -- "$result/capture.json" "$result/$name-capture.json"
        mv -- "$result/capture.bin" "$result/$name-capture.bin"
    done
    current=$work/current-capture/gpt
    original=$work/original-capture/gpt
fi
snapshot "$current" "$result/current"
snapshot "$original" "$result/original"
current=$result/current
original=$result/original
current_manifest=$current/manifest.json
original_manifest=$original/manifest.json

profile=$(jq -er .firmware_profile "$current_manifest")
read -r bytes sector < <(jq -er '
    .target_identity | select(.bytes>0 and .bytes<=549755813888 and (.logical_sector_bytes==512 or .logical_sector_bytes==4096)) |
    [.bytes,.logical_sector_bytes] | @tsv
' "$current_manifest")
(( bytes % sector == 0 )) || fail 'GPT capture capacity is not sector-aligned.'
jq -en --arg capture "$capture_unit" --slurpfile old "$original_manifest" --slurpfile now "$current_manifest" '
    $old[0] as $a | $now[0] as $b |
    $a.target_identity as $x | $b.target_identity as $y |
    $a.firmware_profile==$b.firmware_profile and
    ($x|[.kind,.bytes,.logical_sector_bytes,.device_family])==($y|[.kind,.bytes,.logical_sector_bytes,.device_family]) and
    (if $x.kind=="regular-image" then
        $capture!="-" or
        ($x|[.path,.file_device,.file_inode,.uid,.gid,.mode])==($y|[.path,.file_device,.file_inode,.uid,.gid,.mode])
    elif $x.kind=="live-block" then
        $x.partition==false and $y.partition==false and $x.unit_identity_available and $y.unit_identity_available and
        ($x.unit_identity_sha256|test("^[a-f0-9]{64}$")) and $x.unit_identity_sha256==$y.unit_identity_sha256 and
        $x.lun_address==$y.lun_address and $x.disk_guid==$y.disk_guid
    else false end) and
    ($a.regions|map([.name,.offset,.bytes])|sort)==($b.regions|map([.name,.offset,.bytes])|sort)
' >/dev/null || fail 'The two GPT captures differ in device identity or geometry.'
if [[ $action == setup ]]; then
    if [[ $state_tool == bundled ]]; then
        state_command=(bash "$here/make-boot-state-image.sh")
    else
        [[ -f $state_tool && -x $state_tool ]] || fail 'The Senemos boot-state image tool is required for installation.'
        state_command=("$(realpath -e -- "$state_tool")")
    fi
    [[ $(jq -er .partition_table_sha256 "$current_manifest") == "$(jq -er .partition_table_sha256 "$original_manifest")" &&
       $(jq -r .stock_gpt_manifest_sha256 "$receipt") == '' ]] ||
        fail 'A clean installation requires the unmodified GPT.'
    jq -en --slurpfile old "$original_manifest" --slurpfile now "$current_manifest" \
        '($old[0].regions|sort_by(.name))==($now[0].regions|sort_by(.name))' >/dev/null ||
        fail 'The current GPT bytes differ from the original backup.'
else
    [[ $(jq -er .stock_gpt_manifest_sha256 "$receipt") == "$(digest "$original_manifest")" &&
       $(jq -er .partition_table_sha256 "$current_manifest") != "$(jq -er .partition_table_sha256 "$original_manifest")" ]] ||
        fail 'Stock restore requires the acknowledged original GPT and a changed layout.'
fi

# Rehydrate only metadata in a new sparse regular file. The verified captures
# stay available unchanged. The existing GPT planner supplies the write ranges.
disk=$work/rehearsal.raw
truncate -s "$bytes" "$disk"
rehydrate() {
    local directory=$1 name offset length
    while IFS=$'\t' read -r name offset length; do
        dd if="$directory/$name.bin" of="$disk" bs="$sector" seek="$((offset/sector))" count="$((length/sector))" \
            iflag=fullblock conv=notrunc status=none
    done < <(jq -er '.regions[] | [.name,.offset,.bytes] | @tsv' "$directory/manifest.json")
}
rehydrate "$original"
image_args=(--image "$disk" --sector-size "$sector")
run_gpt gpt backup "${image_args[@]}" --profile "$profile" --output "$work/original"
rehydrate "$current"
rehearsal_stock_hash=
if [[ $action == restore-default ]]; then rehearsal_stock_hash=$(digest "$work/original/manifest.json"); fi
jq --arg stock "$rehearsal_stock_hash" '.stock_gpt_manifest_sha256=$stock' "$receipt" > "$work/rehearsal-receipt.json"
run_gpt dualboot plan "$request" "${image_args[@]}" --profile "$profile" --original-gpt "$work/original" \
    --installer-receipt "$work/rehearsal-receipt.json" --archive-sha256 "$archive_hash" --bootloader-serial "$serial" \
    --output "$work/plan.json"

jq -e '.gpt | select(.execution_scope=="GPT_METADATA_ONLY")' "$work/plan.json" > "$work/gpt-plan.json"
run_gpt gpt execute "$work/gpt-plan.json" "${image_args[@]}" \
    --journal "$work/journal" --confirm "$(jq -er .plan_sha256 "$work/gpt-plan.json")"
jq -e '.state=="COMMITTED" and .verified==true' "$work/journal/journal.json" > /dev/null

mkdir "$result/replacement"
while IFS=$'\t' read -r name expected; do
    source=$work/journal/after-$name.bin
    [[ $(digest "$source") == "$expected" ]]
    install -m600 -- "$source" "$result/replacement/$name.bin"
done < <(jq -er '.after[] | [.name,.sha256] | @tsv' "$work/gpt-plan.json")
state_hash=
if [[ $action == setup ]]; then
    mapfile -t ids < <(jq -er '.boot_registration | .uke_boot_state,.linux,.userdata,.super,(.fedora_rescue // "-")' "$work/plan.json")
    [[ ${#ids[@]} == 5 ]]
    read -r epoch < /proc/sys/kernel/random/uuid
    "${state_command[@]}" "${ids[@]}" "$epoch" > "$result/uke_boot_state.img"
    [[ $(stat -c %s "$result/uke_boot_state.img") == 4194304 ]]
    state_hash=$(digest "$result/uke_boot_state.img")
fi
payload_plan_hash=
if [[ $action == setup ]]; then
    zip_names=$(unzip -Z1 "$archive")
    if grep -Fxq manifest.json <<< "$zip_names"; then
        [[ $(grep -Fxc manifest.json <<< "$zip_names") == 1 ]] || fail 'The release manifest is duplicated.'
        unzip -p "$archive" manifest.json | head -c 65537 > "$work/release-manifest.json"
        (( $(stat -c %s "$work/release-manifest.json") <= 65536 )) || fail 'The release manifest is too large.'
        has_shared_assets=$(jq -ser 'select(length==1 and (.[0]|type=="object")) | .[0] | has("shared_install_assets") | tostring' \
            "$work/release-manifest.json") || fail 'The release manifest is invalid.'
        if [[ $has_shared_assets == true ]]; then
            bash "$here/prepare-shared-payloads.sh" "$archive" "$work/release-manifest.json" \
                "$work/plan.json" "$result/uke_boot_state.img" "$archive_hash" "$result/payload-plan.json" "$result/linux_swap.img"
            payload_plan_hash=$(digest "$result/payload-plan.json")
        fi
    fi
fi
if [[ -z $payload_plan_hash ]]; then
    [[ $(digest "$archive") == "$archive_hash" ]] || fail 'The ZIP changed during plan preparation.'
fi
unit=$capture_unit
if [[ $unit == - ]]; then
    unit=$(jq -er 'if .target_identity.kind=="live-block" then .target_identity.unit_identity_sha256 else "-" end' "$current_manifest")
fi
{
    printf 'UKE-GPT-APPLY 1\n%s %s %s %s\n' "$sector" "$bytes" "$action" "$unit"
    for source in "$original" "$current" "$result/replacement"; do
        for name in protective_mbr primary_header primary_table backup_table backup_header; do
            cat -- "$source/$name.bin"
        done
    done
} > "$result/gpt-transaction.bin"
jq -n --slurpfile plan "$work/plan.json" --arg serial "$serial" --arg archive "$archive_hash" \
    --arg request "$(digest "$request")" --arg receipt "$(digest "$receipt")" \
    --arg original "$(digest "$original_manifest")" --arg current "$(digest "$current_manifest")" --arg state "$state_hash" \
    --arg transaction "$(digest "$result/gpt-transaction.bin")" --arg payload_plan "$payload_plan_hash" '
    $plan[0] as $p |
    {schema:1,format:"uke-pc-partition-bundle",action:$p.request.action,$serial,archive_sha256:$archive,
     request_sha256:$request,receipt_sha256:$receipt,original_manifest_sha256:$original,current_manifest_sha256:$current,
     gpt_transaction_sha256:$transaction,payload_plan_sha256:(if $payload_plan=="" then null else $payload_plan end),
     state_image_sha256:(if $state=="" then null else $state end),
     confirmation_phrase:$p.confirmation_phrase,old_rows:$p.old_rows,new_rows:$p.new_rows,preserved:$p.gpt.untouched,
     before:$p.gpt.before,replacement:$p.gpt.after,boot_registration:$p.boot_registration,
     verified_on_regular_image:true,requires_live_identity_binding:true,applied_to_device:false}
' > "$result/partition-bundle.json"
(
    cd "$result"
    find . -type f ! -path ./SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
    sha256sum -c --strict --quiet SHA256SUMS
)
mv -T --no-clobber -- "$result" "$out"
[[ ! -e $result ]]

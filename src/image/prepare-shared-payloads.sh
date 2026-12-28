#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Bind the selected Fedora and Android payloads to the verified partition request.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ ( $# == 6 || $# == 7 ) && -f $1 && -f $2 && -f $3 && -f $4 && ! -L $4 && ${5:-} =~ ^[0-9a-f]{64}$ && ! -e $6 && ! -L $6 ]] ||
    fail "Usage: ${0##*/} ZIP RELEASE_MANIFEST PARTITION_PLAN BOOT_STATE_IMAGE VERIFIED_ZIP_SHA256 NEW_OUTPUT_PATH [NEW_SWAP_HEADER]"
archive=$(realpath -e -- "$1")
manifest=$2
plan=$3
state=$4
archive_sha=$5
output=$6
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
digest() { sha256sum < "$1" | cut -d ' ' -f1; }

unzip -Z1 "$archive" > "$work/names"
member_size() {
    local file=$1
    [[ $(grep -Fxc -- "$file" "$work/names") == 1 ]] || return 1
    unzip -Z -l "$archive" "$file" | awk -v name="$file" '
        NF==10 && $1 ~ /^-/ && $NF==name && $4 ~ /^[1-9][0-9]*$/ { print $4; n++ }
        END { if (n!=1) exit 1 }'
}
verify_member() {
    local file=$1 sha=$2 size=$3 measured actual
    measured=$(member_size "$file") || fail "Missing or duplicated ZIP member $file."
    [[ $measured == "$size" ]] || fail "Unexpected stored size for $file."
    # Bound the expanded ZIP stream without retaining a second image on the PC.
    actual=$(unzip -p "$archive" "$file" | head -c "$((size+1))" | sha256sum) ||
        fail "Cannot read ZIP member $file."
    [[ ${actual%% *} == "$sha" ]] || fail "ZIP digest differs for $file."
}

verify_sparse_size() {
    local file=$1 expected=$2 header blocks
    local -a h
    header=$(set +o pipefail; unzip -p "$archive" "$file" | od -An -v -N28 -tu1 | tr '\n' ' ')
    read -r -a h <<< "$header"
    [[ ${#h[@]} == 28 && "${h[*]:0:16}" == '58 255 38 237 1 0 0 0 28 0 12 0 0 16 0 0' ]] ||
        fail "Invalid Android sparse header for $file."
    blocks=$((h[16] + (h[17]<<8) + (h[18]<<16) + (h[19]<<24)))
    (( blocks*4096 == expected )) || fail "The sparse size differs for $file."
}

# Match the bounded release manifest member before selecting install targets.
manifest_size=$(stat -c %s -- "$manifest")
(( manifest_size > 0 && manifest_size <= 65536 )) || fail 'Unexpected release manifest size.'
manifest_sha=$(digest "$manifest")
verify_member manifest.json "$manifest_sha" "$manifest_size"
[[ $(stat -c %s -- "$state") == 4194304 ]] || fail 'Expected the 4 MiB boot-state image.'
state_sha=$(digest "$state")

jq -e --slurpfile plan "$plan" '
    def digest: type=="string" and test("^[a-f0-9]{64}$");
    def bytes: type=="number" and . == floor and . > 0 and . <= 549755813888;
    def gpt_row:
        .role==.label and (.role|IN("userdata","linux","uke_boot_state","linux_boot","esp","fedora_rescue","linux_swap"))
        and (.bytes|bytes);
    .shared_install_assets as $s |
    .schema_version==1 and .artifact_kind=="uke-rawhide-super-fastboot" and
    $s.receipt=="shared-android-cohort.json" and ($s.receipt_sha256|digest) and
    $s.boot=="shared-boot.img" and $s.vbmeta=="shared-vbmeta.img" and
    $s.vbmeta_system=="shared-vbmeta_system.img" and $s.fedora_root=="userdata.img" and
    (.kernel_release|type=="string" and test("^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-unstable$")) and
    ($plan | length==1) and ($plan[0].format=="ure-multiboot-plan" and $plan[0].request.action=="setup" and
      $plan[0].request.userdata_filesystem=="f2fs") and
    ([$plan[0].commands[] | select(.role=="linux") | [.operation,.archive_member,.scope]] ==
      [["install-fedora-root",$s.fedora_root,"original-userdata-only"]]) and
    ($plan[0].new_rows |
        type=="array" and all(.[]; gpt_row) and
        ((map(.label)|length) == (map(.label)|unique|length)) and
        any(.[]; .label=="userdata" and .bytes>=68719476736) and
        any(.[]; .label=="linux" and .bytes>=42949672960) and
        any(.[]; .label=="uke_boot_state" and .bytes==4194304))
' "$manifest" >/dev/null || fail 'The release and reviewed GPT do not provide a shared install layout.'

receipt_size=$(member_size shared-android-cohort.json) || fail 'The Android cohort receipt is absent.'
(( receipt_size <= 32768 )) || fail 'The Android cohort receipt is too large.'
unzip -p "$archive" shared-android-cohort.json | head -c "$((receipt_size+1))" > "$work/android.json"
receipt_sha=$(jq -er '.shared_install_assets.receipt_sha256' "$manifest")
[[ $(stat -c %s "$work/android.json") == "$receipt_size" &&
   $(digest "$work/android.json") == "$receipt_sha" ]] || fail 'The Android cohort receipt digest differs.'
jq -e --slurpfile release "$manifest" '
    def digest: type=="string" and test("^[a-f0-9]{64}$");
    .schema_version==1 and .evidence_class=="source-built" and .boot_profile=="systemd-shared-v1" and
    .release_id==$release[0].kernel_release and
    all(.vbmeta_digest,.android_payload_sha256,.receipt_sha256; digest) and
    all(.images["init_boot.img"],.images["vendor_boot.img"],.images["dtbo.img"],.images["system.img"],
        .images["vendor.img"],.images["odm.img"],.images["system_ext.img"],.images["product.img"]; digest) and
    .images["boot.img"]==$release[0].images["shared-boot.img"].sha256 and
    .images["vbmeta.img"]==$release[0].images["shared-vbmeta.img"].sha256 and
    .images["vbmeta_system.img"]==$release[0].images["shared-vbmeta_system.img"].sha256
' "$work/android.json" >/dev/null || fail 'The signed Android cohort differs from the selected Linux release.'

jq -er --slurpfile plan "$plan" '
    def member($partition;$file):
        .images[$file] |
        select((.sha256|type=="string" and test("^[a-f0-9]{64}$")) and
             all(.stored_bytes,.expanded_bytes;type=="number" and .==floor and .>0 and .<=17179869184)) |
        [$partition,$file,.sha256,.stored_bytes,.expanded_bytes];
    . as $release |
    $plan[0].new_rows[] | .label as $target |
    if $target == "userdata" or $target == "linux_swap" or $target == "uke_boot_state" then empty
    else
        .bytes as $capacity |
        ({"linux":$release.shared_install_assets.fedora_root,
          "linux_boot":"linux_boot.img","esp":"esp.img","fedora_rescue":"fedora_rescue.img"}[$target]) as $file |
        ($release | member($target;$file)) as $entry |
        ($entry + [$capacity]) | @tsv
    end
' "$manifest" > "$work/data-inputs"
# Ensure a missing manifest entry cannot silently drop a requested role.
expected_data=$(jq -er '[.new_rows[] | select(.label|IN("linux","linux_boot","esp","fedora_rescue"))] | length' "$plan")
(( $(wc -l < "$work/data-inputs") == expected_data )) || fail 'The ZIP is missing a requested Fedora image.'

: > "$work/data.jsonl"
while IFS=$'\t' read -r target file sha stored expanded capacity; do
    (( expanded <= capacity )) || fail "The $file image exceeds the reviewed $target partition."
    verify_member "$file" "$sha" "$stored"
    verify_sparse_size "$file" "$expanded"
    jq -nc --arg partition "$target" --arg member "$file" --arg sha256 "$sha" \
        --argjson stored_bytes "$stored" --argjson expanded_bytes "$expanded" --argjson partition_bytes "$capacity" '
        {$partition,operation:"flash",source:{kind:"zip-member",$member,$sha256,$stored_bytes,$expanded_bytes},$partition_bytes}
    ' >> "$work/data.jsonl"
done < "$work/data-inputs"

: > "$work/boot.jsonl"
for partition in vbmeta_system vbmeta boot; do
    file=shared-$partition.img
    data=$(jq -er --arg file "$file" '
        .images[$file] |
        select((.sha256|test("^[a-f0-9]{64}$")) and (.stored_bytes==.expanded_bytes)) |
        [.sha256,.stored_bytes] | @tsv
    ' "$manifest")
    IFS=$'\t' read -r sha stored <<< "$data"
    [[ $stored =~ ^[1-9][0-9]{2,8}$ ]] || fail "Invalid shared $partition image size."
    if [[ $partition == boot ]]; then
        (( stored == 100663296 )) || fail 'Unexpected shared boot partition image size.'
    else
        (( stored >= 256 && stored <= 8192 )) || fail 'Unexpected shared vbmeta image size.'
    fi
    verify_member "$file" "$sha" "$stored"
    jq -nc --arg partition "$partition" --arg member "$file" --arg sha256 "$sha" --argjson stored_bytes "$stored" '
        {$partition,operation:"flash",source:{kind:"zip-member",$member,$sha256,$stored_bytes}}
    ' >> "$work/boot.jsonl"
done

[[ $(digest "$archive") == "$archive_sha" ]] || fail 'The release ZIP differs from its independently reviewed digest.'
swap_row=$(jq -r '.new_rows[] | select(.label=="linux_swap") | [.bytes,.partuuid] | @tsv' "$plan")
if [[ -n $swap_row ]]; then
    [[ $# == 7 && ${7##*/} == linux_swap.img && ! -e $7 && ! -L $7 ]] ||
        fail 'A new swap header destination is required for the selected linux_swap partition.'
    IFS=$'\t' read -r capacity swap_uuid <<< "$swap_row"
    [[ $capacity =~ ^[1-9][0-9]{9,11}$ && $swap_uuid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] ||
        fail 'Invalid linux_swap capacity or UUID.'
    (( capacity >= 1073741824 && capacity % 4096 == 0 )) || fail 'Invalid linux_swap geometry.'

    # The temporary regular file is sparse. The 4 KiB Senemos page holds the
    # swap header for the whole allocation. Fastboot transfers just that page.
    truncate -s "$capacity" "$work/swap.raw"
    mkswap -p 4096 -L linux_swap -U "$swap_uuid" "$work/swap.raw" >&2
    [[ $(blkid -p -s TYPE -o value "$work/swap.raw") == swap &&
       $(blkid -p -s LABEL -o value "$work/swap.raw") == linux_swap &&
       $(blkid -p -s UUID -o value "$work/swap.raw") == "$swap_uuid" ]] || fail 'The generated swap signature differs.'
    read -r version last_page < <(od --endian=little -An -j 1024 -N8 -tu4 "$work/swap.raw")
    [[ $version == 1 && $last_page == "$((capacity/4096-1))" ]] || fail 'The swap header does not cover the selected partition.'
    (set -o noclobber; head -c 4096 "$work/swap.raw" > "$7")
    jq -nc --arg sha256 "$(digest "$7")" --argjson partition_bytes "$capacity" '
        {partition:"linux_swap",operation:"flash",source:{kind:"verified-bundle",file:"linux_swap.img",$sha256,stored_bytes:4096},$partition_bytes}
    ' >> "$work/data.jsonl"
fi
jq -n --arg archive_sha256 "$archive_sha" --arg release_manifest_sha256 "$manifest_sha" \
    --arg receipt_sha256 "$receipt_sha" --arg state_sha256 "$state_sha" --slurpfile release "$manifest" --slurpfile layout "$plan" \
    --slurpfile data "$work/data.jsonl" --slurpfile boot "$work/boot.jsonl" '
    $layout[0].new_rows as $rows |
    {schema:1,format:"uke-shared-fastboot-payload-plan",$archive_sha256,$release_manifest_sha256,
      kernel_release:$release[0].kernel_release, requires_post_gpt_readback:true,
      fedora:$data,
      boot_state:{partition:"uke_boot_state",operation:"flash",partition_bytes:4194304,
        source:{kind:"verified-bundle",file:"uke_boot_state.img",sha256:$state_sha256,stored_bytes:4194304}},
      android_userdata:{partition:"userdata",operation:"recreate",filesystem:"f2fs",
        partition_bytes:($rows[]|select(.label=="userdata").bytes)},
      swap:{mode:(if any($rows[];.label=="linux_swap") then "partition" else "swapfile" end)},
      shared_boot:{$receipt_sha256,requires_installed_android_cohort:true,images:$boot}}
' > "$work/payload-plan.json"
(set -o noclobber; cat "$work/payload-plan.json" > "$output")

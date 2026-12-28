#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Materialize only the images in the reviewed shared-boot install plan.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# == 4 && -f $1 && ! -L $1 && -d $2 && ${3:-} =~ ^[a-fA-F0-9]{64}$ && ! -e $4 && ! -L $4 ]] ||
    fail "Usage: ${0##*/} ARCHIVE.zip PARTITION_BUNDLE REVIEWED_BUNDLE_SHA256 NEW_OUTPUT_DIRECTORY"
archive=$(realpath -e -- "$1")
bundle=$(realpath -e -- "$2")
review_sha=${3,,}
parent=$(realpath -e -- "$(dirname -- "$4")")
[[ -d $parent ]] || fail 'Choose an existing local output parent.'
output=$parent/$(basename -- "$4")
work=$(mktemp -d -- "$parent/.uke-payloads.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
digest() { sha256sum < "$1" | cut -d ' ' -f1; }

for file in partition-bundle.json payload-plan.json; do
    [[ -f $bundle/$file && ! -L $bundle/$file ]] || fail "Missing reviewed $file."
    head -c 32769 -- "$bundle/$file" > "$work/$file"
    (( $(wc -c < "$work/$file") <= 32768 )) || fail "Unexpected size for $file."
done
payload_sha=$(digest "$work/payload-plan.json")
[[ $(digest "$work/partition-bundle.json") == "$review_sha" ]] || fail 'The transaction bundle differs from the reviewed digest.'
jq -se --arg payload "$payload_sha" --slurpfile manifest "$work/partition-bundle.json" '
    def digest: type=="string" and test("^[a-f0-9]{64}$");
    def positive_bytes: type=="number" and .==floor and .>0;
    def source_size: positive_bytes and .<=17179869184;
    def entry($phase;$member):
        {phase:$phase,partition,member:$member,file:(if .partition=="linux" then "linux.img" else $member end),
         sha256:.source.sha256,stored_bytes:.source.stored_bytes};
    def exact_role($p):
        [.[] | select(.label==$p and .role==$p) | .bytes];

    select(length==1 and ($manifest|length)==1) | .[0] as $plan | $manifest[0] as $bundle |
    select($bundle.schema==1 and $bundle.format=="uke-pc-partition-bundle" and $bundle.action=="setup" and
           $bundle.requires_live_identity_binding==true and $bundle.verified_on_regular_image==true and
           $bundle.applied_to_device==false and $bundle.payload_plan_sha256==$payload and
           ($bundle.archive_sha256|digest) and ($bundle.state_image_sha256|digest)) |
    select($plan.schema==1 and $plan.format=="uke-shared-fastboot-payload-plan" and
           $plan.archive_sha256==$bundle.archive_sha256 and $plan.requires_post_gpt_readback==true and
           $plan.shared_boot.requires_installed_android_cohort==true and ($plan.shared_boot.receipt_sha256|digest)) |
    {linux:"userdata.img",linux_boot:"linux_boot.img",esp:"esp.img",fedora_rescue:"fedora_rescue.img",linux_swap:"linux_swap.img"} as $fedora |
    {boot:"shared-boot.img",vbmeta:"shared-vbmeta.img",vbmeta_system:"shared-vbmeta_system.img"} as $boot |
    ($bundle.new_rows | map(select(.role as $r | $fedora|has($r)) | .role) | sort) as $selected |
    select(($plan.fedora | type)=="array" and ($selected|unique|length)==($selected|length) and
           ($selected|index("linux"))!=null and ($plan.fedora | map(.partition) | sort)==$selected) |
    select(all($plan.fedora[];
          .partition as $p | .partition_bytes as $capacity |
          .operation=="flash" and
          (if $p=="linux_swap" then
               .source.kind=="verified-bundle" and .source.file==$fedora[$p] and .source.stored_bytes==4096 and $capacity>=1073741824
           else .source.kind=="zip-member" and .source.member==$fedora[$p] and
               (.source.expanded_bytes|positive_bytes) and .source.expanded_bytes<=$capacity end) and
          (.source.sha256|digest) and (.source.stored_bytes|source_size) and
          ($capacity|positive_bytes and .<=549755813888) and
          ($bundle.new_rows | exact_role($p))==[$capacity])) |
    select($plan.boot_state.partition=="uke_boot_state" and $plan.boot_state.operation=="flash" and
           $plan.boot_state.source.kind=="verified-bundle" and $plan.boot_state.source.file=="uke_boot_state.img" and
           $plan.boot_state.source.sha256==$bundle.state_image_sha256 and $plan.boot_state.source.stored_bytes==4194304 and
           $plan.boot_state.partition_bytes==4194304 and ($bundle.new_rows|exact_role("uke_boot_state"))==[4194304]) |
    select(($plan.shared_boot.images | type)=="array" and
           ($plan.shared_boot.images | map(.partition) | sort)==["boot","vbmeta","vbmeta_system"] and
           all($plan.shared_boot.images[];
               .partition as $p | .operation=="flash" and .source.kind=="zip-member" and
               .source.member==$boot[$p] and (.source.sha256|digest) and (.source.stored_bytes|source_size) and
               (if $p=="boot" then .source.stored_bytes==100663296
                else .source.stored_bytes>=256 and .source.stored_bytes<=8192 end))) |
    {archive_sha256:$plan.archive_sha256,receipt_sha256:$plan.shared_boot.receipt_sha256,
     files:([$plan.fedora[] | entry("fedora";(.source.member // .source.file))] +
            [$plan.boot_state | entry("boot-state";.source.file)] +
            [$plan.shared_boot.images[] | entry("shared-boot";.source.member)])}
' "$work/payload-plan.json" > "$work/selection.json" || fail 'The payload plan differs from the reviewed partition layout.'

archive_sha=$(jq -er .archive_sha256 "$work/selection.json")
[[ $(digest "$archive") == "$archive_sha" ]] || fail 'The ZIP differs from the reviewed install plan.'
unzip -Z -l "$archive" > "$work/zip-entries"
zip_size() {
    awk -v name="$1" '
        NF==10 && $1 ~ /^[l?d-]/ && $NF==name {
            count++;
            if ($1 ~ /^-/ && $4 ~ /^[1-9][0-9]*$/) { size=$4; regular++ }
        }
        END { if (count!=1 || regular!=1) exit 1; print size }
    ' "$work/zip-entries"
}
receipt=shared-android-cohort.json
receipt_size=$(zip_size "$receipt") || fail 'Expected one regular Android cohort receipt in the ZIP.'
[[ $receipt_size =~ ^[1-9][0-9]{0,4}$ && $receipt_size -le 32768 ]] || fail 'Unexpected Android cohort receipt size.'
needed=$(jq -er '[.files[].stored_bytes] | add' "$work/selection.json")
available=$(df -Pk -- "$parent" | awk 'NR==2 {print $4}')
read -r inode_total inodes < <(df -Pi -- "$parent" | awk 'NR==2 {print $2, $4}')
min_inodes=$(jq -er '.files | length + 16' "$work/selection.json")
[[ $available =~ ^[0-9]{1,15}$ ]] || fail 'Cannot determine the available storage.'
(( available >= (needed+receipt_size+1073741824+65535)/1024 )) ||
    fail 'Insufficient space for selected images and the local reserve.'
[[ $inode_total == 0 || $inodes =~ ^[0-9]{1,15}$ && $inodes -ge $min_inodes ]] ||
    fail 'Insufficient file entries for payload staging.'

mkdir -- "$work/result"
write_member() {
    local name=$1 file=$2 bytes=$3 sha=$4
    [[ $(zip_size "$name") == "$bytes" ]] || fail "Missing, duplicated or invalid ZIP member $name."
    unzip -p "$archive" "$name" | head -c "$((bytes+1))" > "$work/result/$file" || fail "Could not extract $name."
    [[ $(stat -c %s -- "$work/result/$file") == "$bytes" && $(digest "$work/result/$file") == "$sha" ]] ||
        fail "Extracted bytes differ for $name."
}
while IFS=$'\t' read -r phase member file bytes sha; do
    if [[ $phase == boot-state || $member == linux_swap.img ]]; then
        [[ -f $bundle/$member && ! -L $bundle/$member ]] || fail "The verified bundle image $member is absent."
        head -c "$((bytes+1))" -- "$bundle/$member" > "$work/result/$file"
        [[ $(stat -c %s -- "$work/result/$file") == "$bytes" && $(digest "$work/result/$file") == "$sha" ]] ||
            fail "The copied image $member differs from the partition bundle."
    else
        write_member "$member" "$file" "$bytes" "$sha"
    fi
done < <(jq -er '.files[] | [.phase,.member,.file,.stored_bytes,.sha256] | @tsv' "$work/selection.json")
receipt_sha=$(jq -er .receipt_sha256 "$work/selection.json")
write_member "$receipt" "$receipt" "$receipt_size" "$receipt_sha"

jq --arg bundle "$review_sha" --arg plan "$payload_sha" '
    {schema:1,format:"uke-shared-payload-staging",reviewed_bundle_sha256:$bundle,payload_plan_sha256:$plan,
      requires_post_gpt_readback:true,requires_installed_android_cohort:true} + .
' "$work/selection.json" > "$work/result/staged-payloads.json"
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -e $work/result ]] || fail 'The staging destination already exists.'
printf '%s\n' "$output"

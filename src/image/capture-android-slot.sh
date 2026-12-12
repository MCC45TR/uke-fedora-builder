#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Match the installed Android slot against a release-pinned image inventory.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail() { printf 'Android slot verification refused. %s\n' "$1" >&2; exit 1; }
[[ ( $# == 7 || ( $# == 8 && $8 == --backup-boot-chain ) ) &&
    -c $1 && -f $2 && ! -L $2 && $3 =~ ^[a-f0-9]{64}$ &&
    $4 =~ ^[ab]$ && -f $5 && ! -L $5 && $6 =~ ^[a-f0-9]{64}$ && ! -e $7 && ! -L $7 ]] ||
    fail "Usage: ${0##*/} SERIAL_DEVICE VERIFIED_GPT_CAPTURE GPT_SHA256 SLOT ANDROID_COHORT COHORT_SHA256 NEW_RECEIPT_OR_BACKUP_DIR [--backup-boot-chain]"
port=$(realpath -e -- "$1") slot=$4 out=$(realpath -m -- "$7")
work=$(mktemp -d "${out}.XXXXXXXX")
settings=
trap 'if [[ -n $settings ]]; then stty -F "$port" "$settings" 2>/dev/null || :; fi; find "$work" -depth -delete' EXIT
capture_version=1
if (( $# == 8 )); then
    capture_version=2
    free_kib=$(df -Pk -- "$work" | awk 'NR==2 {print $4}')
    [[ $free_kib =~ ^[0-9]+$ && $free_kib -ge 1148928 ]] || fail 'The backup destination has insufficient free space.'
fi
digest() { sha256sum < "$1" | cut -d ' ' -f1; }
head -c 65537 -- "$2" > "$work/gpt"
head -c 32769 -- "$5" > "$work/cohort"
gpt_sha=$(digest "$work/gpt") cohort_sha=$(digest "$work/cohort")
[[ $(stat -c %s "$work/gpt") -le 65536 && $gpt_sha == "$3" &&
    $(stat -c %s "$work/cohort") -le 32768 && $cohort_sha == "$6" ]] ||
    fail 'The GPT capture or release inventory differs from its reviewed digest.'

roles=(dtbo init_boot vendor_boot recovery vbmeta_system odm product system system_dlkm system_ext vendor vendor_dlkm)
printf '%s\n' "${roles[@]}" | jq -Rsc 'split("\n") | map(select(length>0))' > "$work/roles"
jq -ser --slurpfile roles "$work/roles" '
    def digest: type=="string" and test("^[a-f0-9]{64}$");
    def size: type=="number" and .>0 and .<=34359738368 and .==floor;
    select(length==1) | .[0] | . as $cohort |
    select(.schema_version==1 and .evidence_class=="source-built" and .boot_profile=="systemd-shared-v1") |
    [$roles[0][] as $name | ($name+".img") as $file |
       {name:$name,bytes:$cohort.image_bytes[$file],sha256:$cohort.images[$file]}] |
    select(all(.[]; (.bytes|size) and (.sha256|digest))) |
    .[] | [.name,.bytes,.sha256] | @tsv
' "$work/cohort" > "$work/inventory" || fail 'The release is missing exact Android image sizes or digests.'

names=(protective_mbr primary_header primary_table backup_table backup_header)
{
    IFS= read -r version
    IFS= read -r geometry
    [[ $version == 'UKE-GPT-CAPTURE 1' &&
        $geometry =~ ^(512|4096)\ [1-9][0-9]{4,11}\ ([a-f0-9]{64})$ ]] || fail 'A bound Uke GPT capture is required.'
    unit=${BASH_REMATCH[2]}
    for name in "${names[@]}"; do
        IFS= read -r row
        [[ $row =~ ^"$name"\ (0|[1-9][0-9]{0,11})\ (512|4096|16384)\ ([a-f0-9]{64})$ ]] ||
            fail 'Unexpected GPT region stamp.'
        printf '%s %s\n' "$name" "${BASH_REMATCH[3]}"
    done
} < "$work/gpt" > "$work/gpt-regions"

nonce=$(od -An -v -N32 -tx1 /dev/urandom | tr -d ' \n')
[[ $nonce =~ ^[a-f0-9]{64}$ ]] || fail 'Cannot allocate a slot capture challenge.'
mapfile -t sizes < <(cut -f2 "$work/inventory")
{
    printf 'UKE-ANDROID-CAPTURE %s\n%s %s %s\n' "$capture_version" "$slot" "$unit" "$nonce"
    cat "$work/gpt-regions"
    tr '\t' ' ' < "$work/inventory"
} > "$work/expected"

settings=$(stty -F "$port" -g)
stty -F "$port" raw -echo clocal -crtscts
exec 3<> "$port"
{
    printf 'GET ANDROID%s %s %s' "$capture_version" "$slot" "$nonce"
    printf ' %s' "${sizes[@]}"
    printf '\n'
} >&3
for ((i=0; i<${#roles[@]}+${#names[@]}+2; ++i)); do
    IFS= read -r -u 3 -t "$((i==0 ? 175 : 6))" -n 160 line ||
        fail 'The provisioning serial port did not return the complete installed-slot capture.'
    printf '%s\n' "$line"
done > "$work/observed"
cmp -s "$work/expected" "$work/observed" ||
    fail 'The installed Android images, slot or GPT do not match the reviewed release.'

publish=$work/result
mkdir "$publish"
if (( capture_version == 2 )); then
    boot_roles=(boot vbmeta vbmeta_system)
    boot_bytes=() boot_hashes=()
    for role in "${boot_roles[@]}"; do
        IFS= read -r -u 3 -t 6 -n 120 line ||
            fail 'Android boot backup headers were incomplete.'
        [[ $line =~ ^"$role"\ ([1-9][0-9]{3,8})\ ([a-f0-9]{64})$ ]] || fail 'Invalid Android boot backup header.'
        bytes=${BASH_REMATCH[1]} sha256=${BASH_REMATCH[2]}
        if [[ $role == boot ]]; then
            (( bytes == 100663296 )) || fail 'Unexpected Android boot partition size.'
        else
            (( bytes >= 4096 && bytes <= 1048576 && bytes % 4096 == 0 )) ||
                fail 'Unexpected Android vbmeta partition size.'
        fi
        printf '%s\n' "$line" >> "$work/observed"
        boot_bytes+=("$bytes")
        boot_hashes+=("$sha256")
    done
    for i in "${!boot_roles[@]}"; do
        role=${boot_roles[i]} bytes=${boot_bytes[i]} sha256=${boot_hashes[i]}
        member=$role.img
        timeout 100 dd bs=256K count="$bytes" iflag=count_bytes,fullblock status=none <&3 > "$publish/$member" ||
            fail "Android $role backup was interrupted."
        [[ $(stat -c %s -- "$publish/$member") == "$bytes" && $(digest "$publish/$member") == "$sha256" ]] ||
            fail "Android $role backup bytes differed from the device digest."
        jq -nc --arg role "$role" --arg member "$member" --arg sha256 "$sha256" --argjson bytes "$bytes" \
            '{$role,$member,$sha256,$bytes}' >> "$work/boot-chain.jsonl"
    done
else
    : > "$work/boot-chain.jsonl"
fi
IFS= read -r -u 3 -t 6 -n 32 done_marker && [[ $done_marker == "END ANDROID$capture_version" ]] ||
    fail 'The device did not finish the Android slot capture.'
exec 3>&-
printf '%s\n' "$done_marker" >> "$work/observed"
jq -n --arg slot "$slot" --arg unit "$unit" --arg nonce "$nonce" --arg gpt "$gpt_sha" --arg cohort "$cohort_sha" \
    --arg capture "$(digest "$work/observed")" --slurpfile chain "$work/boot-chain.jsonl" '
    {schema:1,format:"uke-installed-android-slot",slot:$slot,unit_identity_sha256:$unit,challenge:$nonce,
     gpt_capture_sha256:$gpt,cohort_sha256:$cohort,capture_sha256:$capture,image_prefixes_verified:true} |
     if $chain|length>0 then .boot_chain=$chain else . end
' > "$publish/receipt.json"
if (( capture_version == 2 )); then
    cp -- "$work/observed" "$publish/readback.txt"
    sync -d -- "$publish/"*
    mv -T --no-clobber -- "$publish" "$out"
    [[ ! -e $publish ]] || fail 'The Android boot backup already exists.'
else
    ln -T -- "$publish/receipt.json" "$out" || fail 'The slot receipt already exists.'
fi
printf '%s\n' "$out"

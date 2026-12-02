#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Author an unsigned enrollment from a read-only carrier and verified inputs.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail() { printf 'UKE_FEDORA_RESCUE_REQUEST_REJECTED: %s\n' "$*" >&2; exit 1; }

[[ $# == 12 || $# == 13 ]] ||
    fail "usage: ${0##*/} LAYOUT_READER READER_SHA256 CARRIER CONTAINER VERITY_REPORT VERITY_SHA256 COMPOSITION COMPOSITION_SHA256 KERNEL_INPUTS KERNEL_SHA256 COHORT_ID NEW_OUTPUT [SIGNER_SPKI_SHA256]"
reader=$(realpath -e -- "$1") || fail 'layout reader path is unavailable'
carrier=$(realpath -e -- "$3") || fail 'carrier path is unavailable'
container=$(realpath -e -- "$4") || fail 'verity container path is unavailable'
verity=$(realpath -e -- "$5") || fail 'verity report path is unavailable'
composition=$(realpath -e -- "$7") || fail 'composition report path is unavailable'
kernel=$(realpath -e -- "$9") || fail 'kernel input receipt path is unavailable'
cohort=${11}
output=$(realpath -m -- "${12}")
signer=${13:-}
[[ ! -e ${12} && ! -L ${12} && $cohort =~ ^[0-9a-f]{32}$ && $cohort =~ [1-9a-f] &&
    ( $# == 12 || ( $signer =~ ^[0-9a-f]{64}$ && $signer =~ [1-9a-f] ) ) &&
    -x $reader && $carrier != "$container" ]] || fail 'invalid cohort, signer pin, or output path'
for input in "$1" "$3" "$4" "$5" "$7" "$9"; do
    [[ -f $input && ! -L $input ]] || fail 'inputs must be regular files'
done
for report in "$verity" "$composition" "$kernel"; do
    (( $(stat -c %s -- "$report") <= 65536 )) || fail 'input report exceeds size limit'
done
check_pin() {
    local actual
    [[ $1 =~ ^[0-9a-f]{64}$ && $1 =~ [1-9a-f] ]] || return 1
    actual=$(sha256sum < "$2") || return 1
    [[ ${actual%% *} == "$1" ]]
}
work=$(mktemp -d -- "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/result"
cp -- "$verity" "$work/verity.json"
cp -- "$composition" "$work/composition.json"
cp -- "$kernel" "$work/kernel.json"
if ! check_pin "$2" "$reader" || ! check_pin "$6" "$work/verity.json" ||
   ! check_pin "$8" "$work/composition.json" || ! check_pin "${10}" "$work/kernel.json"; then
    fail 'input hashes differ from their pins'
fi

kernel_identity=$(jq -ers '
    select(length == 1) | .[0] |
    select(.schema_version == 1 and .architecture == "aarch64" and
        (.kernel_release | test("^[1-9][0-9]{0,2}[.](0|[1-9][0-9]{0,2})[.](0|[1-9][0-9]{0,2})-[1-9][0-9]{0,5}-unstable$")) and
        (.kernel_source_commit | test("^[0-9a-f]{40}$") and test("[1-9a-f]")) and
        (.kernel_rpm_evr | test("^[1-9][0-9]{0,2}[.](0|[1-9][0-9]{0,2})[.](0|[1-9][0-9]{0,2})-[1-9][0-9]{0,5}[.]fc[0-9]+$")) and
        (.signing_fingerprint | test("^[0-9a-f]{40}$") and test("[1-9a-f]")) and
        ([.source_rpm_sha256, .core_rpm_sha256, .core_payload_sha256, .module_certificate_sha256] |
            all(.[]; test("^[0-9a-f]{64}$") and test("[1-9a-f]")))) |
    [.kernel_release, .kernel_source_commit, .kernel_rpm_evr, .signing_fingerprint] | @tsv
' "$work/kernel.json") ||
    fail 'invalid signed-kernel input receipt'
read -r release source evr signing_fingerprint <<< "$kernel_identity"
[[ $release == "${evr%.fc*}-unstable" ]] || fail 'kernel release differs from RPM identity'
ext4_sha=$(jq -ers --arg release "$release" --arg source "$source" --arg version "${evr%.fc*}" \
    --arg dist ".${evr##*.}" --arg fingerprint "$signing_fingerprint" '
    select(length == 1) | .[0] |
    select(.schema_version == 1 and .artifact_kind == "unqualified-fedora-rescue-root" and
        .architecture == "aarch64" and .filesystem == "ext4" and .label == "FEDORA_RESCUE" and
        .installed_root_profile == "linux" and .signatures_verified == true and
        .original_fedora_userspace == true and .matching_kernel_payload_verified == true and
        .python_payload_audited == true and .ext4_readback_verified == true and
        .selinux_labels_verified == true and .root_read_only == true and
        .userdata_automount == false and .root_password_locked == true and
        .kernel.kernel_rpm_signature == "verified COPR signature" and .kernel.kernel_release == $release and
        .kernel.kernel_source_commit == $source and .kernel.rpm_version_release == $version and
        .kernel.rpm_dist == $dist and (.kernel.kernel_key_fingerprint | ascii_downcase) == $fingerprint) |
    .sha256 | select(test("^[0-9a-f]{64}$") and test("[1-9a-f]"))
' "$work/composition.json") || fail 'Fedora root composition differs from the signed kernel'

carrier_state=$(stat -c '%d %i %s %y %z' -- "$carrier")
container_state=$(stat -c '%d %i %s %y %z' -- "$container")
super=$(stat -c %s -- "$carrier")
capacity=$(stat -c %s -- "$container")
((super >= 4294967296 && super <= 2199023255552 && super % 4096 == 0 &&
    capacity >= 805306368 && capacity < super && capacity % 4096 == 0)) ||
    fail 'invalid carrier or container capacity'
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=packaging/rpm/protected-cohort-source-check/src/image/rescue-verity-layout.sh
source "$here/../../packaging/rpm/protected-cohort-source-check/src/image/rescue-verity-layout.sh"
geometry=$(rescue_verity_layout "$capacity")
verity_parameters=$(jq -ers --arg ext4 "$ext4_sha" --argjson geometry "$geometry" '
    select(length == 1) | .[0] |
    select(.schema_version == 1 and .artifact_kind == "unqualified-verity-rescue-container" and
        .input_ext4_sha256 == $ext4 and .layout == $geometry and
        .original_tool_userspace_verification_passed == true and
        (.container_sha256 | test("^[0-9a-f]{64}$") and test("[1-9a-f]")) and
        (.root_hash | test("^[0-9a-f]{64}$") and test("[1-9a-f]")) and (.salt | test("^[0-9a-f]{64}$"))) |
    [.container_sha256, .root_hash, .salt] | @tsv
' "$work/verity.json") || fail 'verity report differs from root digest or geometry'
read -r container_sha root_hash salt <<< "$verity_parameters"
read -r data_blocks hash_bytes_offset hash_blocks < <(jq -er '[.data_blocks,.hash_offset_bytes,.hash_blocks] | @tsv' <<< "$geometry")

metadata_before=$(dd if="$carrier" bs=1M count=1 iflag=fullblock status=none | sha256sum)
layout=$work/result/observed-layout.json
timeout --kill-after=2s 10s "$reader" "$carrier" "$capacity" > "$layout" ||
    fail 'native LP readback refused the carrier'
[[ -s $layout && $(stat -c %s -- "$layout") -le 16384 ]] || fail 'native LP report exceeds size limit'
extent=$(jq -ers --argjson super "$super" --argjson capacity "$capacity" '
    select(length == 1) | .[0] |
    select(.schema_version == 1 and .layout == "fedora-standalone-rescue-v1" and
        .logical_partition == "fedora_rescue" and .logical_group == "fedora_volumes" and
        .verified_metadata_slots == [0,1,2] and .super_bytes == $super) |
    .mapping |
    select(.start_sector == (($super-$capacity)/512) and .start_sector % 2048 == 0 and
        .sectors == $capacity/512) |
    [.start_sector, .sectors] | @tsv
' "$layout") || fail 'LP result differs from the standalone Fedora tail extent'
read -r start sectors <<< "$extent"
[[ $start =~ ^[1-9][0-9]*$ && $sectors =~ ^[1-9][0-9]*$ ]] || fail 'LP report has noncanonical sector counts'

check_pin "$container_sha" "$container" || fail 'rescue container bytes differ from the verity report'
extent_hash=$(dd if="$carrier" bs=1M iflag=skip_bytes,count_bytes,fullblock \
    skip="$((start * 512))" count="$capacity" status=none | sha256sum)
[[ ${extent_hash%% *} == "$container_sha" ]] || fail 'carrier bytes differ from the verified rescue container'
timeout --kill-after=2s 120s veritysetup --no-superblock --format=1 --hash=sha256 \
    --data-block-size=4096 --hash-block-size=4096 --data-blocks="$data_blocks" \
    --hash-offset="$hash_bytes_offset" --salt="$salt" verify "$container" "$container" "$root_hash" ||
    fail 'dm-verity rejected the rescue container'
debugfs -R "cat /usr/share/senemos/uke/$release/source-commit" "$container" 2>/dev/null |
    cmp -s - <(printf '%s\n' "$source") || fail 'rescue filesystem lacks the matching kernel source stamp'
marker=/usr/libexec/uke-rescue/credential-source
debugfs -R "stat $marker" "$container" > "$work/marker.stat" 2>&1
if ! grep -Eq 'Type: regular[[:space:]]+Mode:[[:space:]]+0?444([[:space:]]|$)' "$work/marker.stat" ||
   ! grep -Eq '^User:[[:space:]]+0[[:space:]]+Group:[[:space:]]+0[[:space:]]' "$work/marker.stat" ||
   ! grep -Eq 'Links:[[:space:]]+1[[:space:]]' "$work/marker.stat" ||
   ! debugfs -R "cat $marker" "$container" 2>/dev/null | cmp -s - <(printf 'linux\n'); then
    fail 'rescue filesystem credential-source differs from the Linux profile'
fi

metadata_after=$(dd if="$carrier" bs=1M count=1 iflag=fullblock status=none | sha256sum)
[[ $metadata_before == "$metadata_after" && $(stat -c '%d %i %s %y %z' -- "$carrier") == "$carrier_state" &&
    $(stat -c '%d %i %s %y %z' -- "$container") == "$container_state" ]] ||
    fail 'carrier or container changed during inspection'
check_pin "$2" "$reader" || fail 'native layout reader changed during inspection'

{
    printf 'UKE-FEDORA-RESCUE-v1\n'
    jq -ncS --arg cohort "$cohort" --arg release "$release" --arg source "$source" \
        --argjson super "$super" --argjson start "$start" --argjson sectors "$sectors" \
        --argjson blocks "$data_blocks" --argjson tree "$hash_blocks" --arg root "$root_hash" \
        --arg salt "$salt" --arg container "$container_sha" '
        {schema_version:1,platform:"xiaomi,uke",cohort_id:$cohort,kernel_release:$release,
         kernel_source_commit:$source,layout:"fedora-standalone-rescue-v1",logical_partition:"fedora_rescue",
         logical_group:"fedora_volumes",super_bytes:$super,logical_block_bytes:4096,rescue_start_sector:$start,
         rescue_sectors:$sectors,verity:{data_blocks:$blocks,hash_start_blocks:$blocks,hash_blocks:$tree,
         root_sha256:$root,$salt,container_sha256:$container}}
    '
} > "$work/result/manifest.bytes"
manifest_hash=$(sha256sum < "$work/result/manifest.bytes")
jq -n --arg manifest_sha256 "${manifest_hash%% *}" --arg metadata_sha256 "${metadata_before%% *}" \
    --arg layout_reader_sha256 "$2" --arg verity_report_sha256 "$6" --arg composition_sha256 "$8" \
    --arg kernel_inputs_sha256 "${10}" --arg signer "$signer" '
    {schema_version:1,artifact_kind:"unsigned-fedora-rescue-signing-input",
     $manifest_sha256,$metadata_sha256,$layout_reader_sha256,$verity_report_sha256,$composition_sha256,
     $kernel_inputs_sha256,expected_signer_spki_sha256:(if $signer == "" then null else $signer end)}
' > "$work/result/signing-request.json"
cp -- "$work/kernel.json" "$work/result/kernel-inputs.json"
cp -- "$work/composition.json" "$work/result/rescue-composition.json"
cp -- "$work/verity.json" "$work/result/rescue-verity.json"
(
    cd -- "$work/result"
    sha256sum -- manifest.bytes observed-layout.json signing-request.json kernel-inputs.json \
        rescue-composition.json rescue-verity.json > SHA256SUMS
)
chmod 0444 "$work/result/"*
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -e $work/result ]] || fail 'output already exists'

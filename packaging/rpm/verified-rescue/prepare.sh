#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare COPR sources from the existing, verified rescue worker outputs.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 4 && -d $1 && -f $2 && $3 =~ ^[1-9][0-9]{0,9}$ && ! -e $4 && ! -L $4 ]]
rescue=$(realpath "$1") profiles=$(realpath "$2") epoch=$3
out=$(realpath -m "$4")
repo=$(cd -- "$(dirname -- "$0")/../../.." && pwd)
info=$rescue/kernel-info.json
composition=$rescue/rescue-composition.json
jq -e --slurpfile info "$info" '
    .architecture=="aarch64" and .signatures_verified and .root_read_only and
    .python_payload_audited and .ext4_readback_verified and .matching_kernel_payload_verified and
    .kernel==$info[0] and
    (.kernel.kernel_profile=="normal" or
      (.kernel.kernel_profile=="unstable" and
       .kernel.kernel_family=="senemos-uke-linux-kernel-mainline-dev" and
       .kernel.kernel_repository=="mcc45tr/uke-linux-dev" and
       .kernel.kernel_key_fingerprint=="67F63EFD4602A9FC1D506C9F323C18871901F98C" and
       .kernel.kernel_release==(.kernel.rpm_version_release+"-unstable") and
       .kernel.rpm_dist==".fc46")) and
    .kernel.kernel_rpm_signature=="verified COPR signature"
' "$composition" >/dev/null
read -r release evr source < <(jq -er '[.kernel_release,(.rpm_version_release+.rpm_dist),.kernel_source_commit] | @tsv' "$info")
[[ $evr =~ ^7[.]3[.][0-9]+-[1-9][0-9]*[.]fc46$ && $source =~ ^[0-9a-f]{40}$ &&
   $release =~ ^[0-9][a-z0-9.-]{0,63}$ ]]
family=senemos-uke-linux-kernel-mainline
if [[ $(jq -er .kernel_profile "$info") == unstable ]]; then family+=-dev; fi
version=${evr%%-*}
rpm_release=${evr#*-}; rpm_release=${rpm_release%.fc46}
read -r boot recovery < <(jq -er --arg release "$release" '
    select(.schema_version==1 and .kernel_release==$release and .kernel_capability_verified) |
    [.userdata_super_sha256,.rescue_sha256] | @tsv
' "$profiles")
[[ $boot =~ ^[0-9a-f]{64}$ && $recovery =~ ^[0-9a-f]{64}$ ]]
(( $(df -PB1 "${out%/*}" | awk 'NR==2 {print $4}') >= 4294967296 ))
work=$(mktemp -d "${out%/*}/verity-rpm.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
name=uke-verified-rescue-$version-$rpm_release
mkdir "$work/$name"
salt=$(printf '%s\n' "$evr" "$source" "$(jq -er .sha256 "$composition")" | sha256sum | cut -d ' ' -f1)
bash "$repo/src/image/build-rescue-verity.sh" "$rescue/rescue.ext4" "$(jq -er .sha256 "$composition")" \
    1073741824 "$epoch" "$salt" "$work/recovery"
stage=$work/$name
mv "$work/recovery/rescue.verity" "$stage/"
jq --arg evr "$evr" --arg release "$release" --arg source "$source" --arg boot "$boot" --arg recovery "$recovery" '
    {schema_version,artifact_kind:"uke-verified-rescue",layout,container_sha256,root_hash,salt,
     kernel_rpm_evr:$evr,kernel_release:$release,kernel_source_commit:$source,
     boot_sha256:$boot,rescue_boot_sha256:$recovery}
' "$work/recovery/rescue-verity.json" > "$stage/recipe.json"
cp "$repo/src/image/verified-rescue.sh" "$repo/LICENSE" "$stage/"
bash "$stage/verified-rescue.sh" verify "$stage/rescue.verity" "$stage/recipe.json"
tar --sort=name --sparse --mtime="@$epoch" --owner=0 --group=0 --numeric-owner \
    -I 'zstd -q -T1 -5' -cf "$work/$name.tar.zst" -C "$work" "$name"
{
    printf '%%global uke_kernel_version %s\n%%global uke_kernel_release %s\n%%global uke_kernel_abi %s\n' "$version" "$rpm_release" "$release"
    printf '%%global uke_kernel_family %s\n' "$family"
    cat "$repo/packaging/rpm/verified-rescue/uke-verified-rescue.spec"
} > "$work/uke-verified-rescue.spec"
mkdir "$out"
mv "$work/$name.tar.zst" "$work/uke-verified-rescue.spec" "$out/"
cp "$stage/recipe.json" "$out/"

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Verify the exact signed companion before a Fastboot archive includes it.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 5 && -f $1 && ! -L $1 && -f $2 && ! -L $2 ]]
archive=$(realpath "$1") key=$(realpath "$2") channel=$3 info=$4 profiles=$5
repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
fingerprint=$(jq -er --arg channel "$channel" '.channels[$channel].fingerprint' "$repo/configs/public-build.json")
key_fingerprints=$(gpg --batch --show-keys --with-colons "$key" |
    awk -F: '$1=="pub"{primary=1} $1=="fpr" && primary{print $10; primary=0}')
[[ $key_fingerprints == "$fingerprint" && $(stat -c %s "$archive") -le 1073741824 ]]
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
rpmkeys --dbpath "$work" --import "$key"
rpmkeys --dbpath "$work" --checksig "$archive" | grep -F 'signatures OK' >&2
evr=$(jq -er '.rpm_version_release+.rpm_dist' "$info")
release=$(jq -er '.kernel_release | select(test("^[0-9][a-z0-9.-]{0,63}$"))' "$info")
[[ $(rpm --dbpath "$work" -qp --qf '%{NAME} %{EPOCHNUM} %{VERSION}-%{RELEASE} %{ARCH}' "$archive") == "uke-verified-rescue 0 $evr aarch64" ]]
rpm --dbpath "$work" -qp --requires "$archive" > "$work/requires"
grep -Fx "senemos-uke-linux-kernel-mainline-core = $evr" "$work/requires" >&2
grep -Fx "/usr/lib/modules/$release/kernel/drivers/md/dm-verity.ko.zst" "$work/requires" >&2
# Compare the signed RPM's file inventory as well as the embedded recipe.
# cpio streams over the recovery data without expanding it onto a workspace.
recipe_path=/usr/share/uke-verified-rescue/recipe.json
image_path=/usr/share/uke-verified-rescue/rescue.verity
rpm --dbpath "$work" -qp --qf '[%{FILENAMES}\t%{FILEDIGESTS}\t%{FILESIZES}\n]' "$archive" > "$work/inventory"
read -r recipe_hash recipe_bytes < <(awk -F '\t' -v p="$recipe_path" '$1==p {print $2,$3}' "$work/inventory")
[[ $recipe_hash =~ ^[0-9a-f]{64}$ && $recipe_bytes =~ ^[1-9][0-9]{0,4}$ && $recipe_bytes -le 16384 ]]
rpm2cpio "$archive" | cpio --quiet --extract --to-stdout ".$recipe_path" > "$work/recipe"
[[ $(stat -c %s "$work/recipe") == "$recipe_bytes" && $(sha256sum "$work/recipe" | cut -d ' ' -f1) == "$recipe_hash" ]]
read -r image_hash image_bytes < <(awk -F '\t' -v p="$image_path" '$1==p {print $2,$3}' "$work/inventory")
jq -e --arg evr "$evr" --arg hash "$image_hash" --arg size "$image_bytes" --slurpfile kernel "$info" --slurpfile boot "$profiles" '
    .schema_version==1 and .artifact_kind=="uke-verified-rescue" and .kernel_rpm_evr==$evr and
    .kernel_release==$kernel[0].kernel_release and .kernel_source_commit==$kernel[0].kernel_source_commit and
    .boot_sha256==$boot[0].userdata_super_sha256 and .rescue_boot_sha256==$boot[0].rescue_sha256 and
    ([.boot_sha256,.rescue_boot_sha256,.root_hash,.salt,.container_sha256] |
        all(type=="string" and test("^[0-9a-f]{64}$"))) and
    .container_sha256==$hash and (.layout.container_bytes|tostring)==$size
' "$work/recipe" >/dev/null
jq --arg sha "$(sha256sum "$archive" | cut -d ' ' -f1)" --arg finger "$fingerprint" '
    {rpm_sha256:$sha,signer_fingerprint:$finger,rpm_evr:.kernel_rpm_evr,
     dm_verity_root_hash:.root_hash,boot_sha256,rescue_boot_sha256,entry:"uke-verified-rescue.rpm",
     auto_flash:false}
' "$work/recipe"

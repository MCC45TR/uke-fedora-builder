#!/usr/bin/env bash
# Offline development archive. There is no physical target or GPT operation here.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 2 && -d $1 && ! -e $2 && ! -L $2 ]]
input=$(realpath "$1")
output=$(realpath -m "$2")
tree=$(cd "$(dirname "$0")/../.." && pwd)
source "$tree/src/public/profile.sh"
source "$tree/src/public/channel.sh"
source "$tree/src/public/ext4-filesystem.sh"
manifest=$input/manifest.json
(cd "$input"; sha256sum --check --strict --quiet SHA256SUMS)
image_profile "$(jq -er .fedora_release "$manifest")" "$(jq -er .desktop "$manifest")" \
    "$(jq -er .default_shell "$manifest")" "$(jq -er .filesystem "$manifest")" \
    "$(jq -er .mode "$manifest")" "$(jq -er .channel "$manifest")"
[[ $PROFILE_BOOT == multib && -z $PROFILE_BLOCK && $PROFILE_FS == ext4 ]]
public_channel "$PROFILE_CHANNEL" "$tree/configs/public-build.json"
jq -e --arg repo "mcc45tr/$PUBLIC_PROJECT" --arg key "$PUBLIC_FINGERPRINT" '
    .device=="uke" and .partition=="linux" and .architecture=="aarch64" and
    .kernel_repository==$repo and .kernel_key_fingerprint==$key and
    .kernel_rpm_signature=="verified COPR signature" and .kernel_rpms_locally_built==false and
    .image_built==true and .rpm_transaction_validated==true and .credentials_included==false and
    .device_private_data_included==false and .selinux_policy_contexts_verified==true and
    .cohort_validation.final_filesystem_hashes_verified==true and .independent_aosp_decoder_verified==true and
    (.kernel_source_commit|test("^[a-f0-9]{40}$")) and (.kernel_release|test("^[0-9][0-9a-zA-Z._-]+$"))
' "$manifest" >/dev/null
abi=$(jq -er .kernel_release "$manifest")
uuid=$(jq -er .cohort_validation.root_filesystem_uuid "$manifest")
public_ext4_uuid_valid "$uuid"
work=$(mktemp -d "${output%/*}/.multib.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
cd "$work"
hash() { sha256sum < "$1" | cut -d' ' -f1; }
[[ $(hash "$input/linux.img") == "$(jq -er .root_sparse_sha256 "$manifest")" ]]
ln -s "$input/linux.img" linux.img
simg2img linux.img linux.raw
[[ $(hash linux.raw) == "$(jq -er .root_raw_sha256 "$manifest")" &&
   $(stat -c %s linux.raw) == "$(jq -er .root_raw_bytes "$manifest")" ]]
public_fastboot_verify_root linux.raw "$uuid"
debugfs -R "dump /usr/lib/modules/$abi/vmlinuz Image" linux.raw
debugfs -R "dump /usr/lib/modules/$abi/dtb/qcom/sm7675-xiaomi-uke.dtb uke.dtb" linux.raw
debugfs -R "cat /usr/lib/modules/$abi/config" linux.raw > kernel.config
for option in EFI_STUB MODULE_SIG_FORCE; do grep -Fxq "CONFIG_$option=y" kernel.config; done
grep -Eq '^CONFIG_INITRAMFS_SOURCE=".+"' kernel.config
[[ -s Image && -s uke.dtb ]]
cmp -n "$(stat -c %s Image)" -i 0:4096 Image "$input/boot-linux.img"
bash "$tree/src/image/build-development-esp.sh" "$abi" "$uuid"
# No stock Fastboot write instructions until the two-partition preflight and
# firmware handoff are qualified. The archive is for the Uke installer only.
cp "$tree"/configs/images/multiboot/install.{sh,ps1} .
jq --arg esp "$(hash esp.img)" --arg efi "$(hash BOOTAA64.EFI)" '
    . + {artifact_kind:"uke-multiboot-development",targets:["esp","linux"],esp_bytes:536870912,
    esp_sparse_sha256:$esp,efi_sha256:$efi,efi_signer:"ephemeral-test",direct_fastboot:false,
    secure_boot_verified:false,physical_boot_tested:false,installation_enabled:false}' "$manifest" >manifest.json
files=(manifest.json install.sh install.ps1 esp.img linux.img)
sha256sum "${files[@]}" > SHA256SUMS
# shellcheck disable=SC2119
name=$(image_archive_name)
mkdir package
zip -q -1 "package/$name" "${files[@]}" SHA256SUMS
unzip -tq "package/$name"
cp manifest.json package/
(cd package; sha256sum "$name" manifest.json > SHA256SUMS)
mv -Tn package "$output"
[[ ! -d package ]]

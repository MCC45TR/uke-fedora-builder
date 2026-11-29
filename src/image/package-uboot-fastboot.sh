#!/usr/bin/env bash
# Assemble the POCO Pad X1 512 GB singleboot installer from checked Actions artifacts.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 4 && -d $1 && -d $2 && ! -e $3 && ! -L $3 && $4 =~ ^[0-9a-f]{40}$ ]]
desktop=$(realpath "$1")
volumes=$(realpath "$2")
output=$(realpath -m "$3")
desktop_builder=$4
repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
profile=$repo/configs/images/rawhide-fastboot
release=7.3.6-35-unstable
source_commit=717f7d6c8fd26d3c066f936101b8c2011391cbf2
boot_sha=90acedcc2de62ae3063734347e5c77de83a9e730fc630e2e9b377da61a9f8a0b
dtbo_sha=74958f51ed384f86e542fefe42c2252c4f309339df5c0850287e983db89fcfda
super_bytes=11274289152
userdata_bytes=8589934592

hash() { sha256sum < "$1" | cut -d ' ' -f1; }
(cd "$desktop"; sha256sum -c --strict SHA256SUMS)
(cd "$volumes"; sha256sum -c --strict SHA256SUMS)
jq -e --arg builder "$desktop_builder" --arg release "$release" --arg source "$source_commit" '
    .device=="uke" and .architecture=="aarch64" and .fedora_release=="rawhide" and
    .channel=="unstable" and .kernel_profile=="unstable" and
    .kernel_family=="senemos-uke-linux-kernel-mainline-unstable" and
    .kernel_repository=="mcc45tr/uke-linux-unstable" and .kernel_rpm_signature=="verified COPR signature" and
    .kernel_release==$release and .kernel_source_commit==$source and
    .rpm_version_release=="7.3.6-35" and .rpm_dist==".fc46" and .builder_commit==$builder and
    .desktop=="kde" and .default_shell=="zsh" and .mode=="singleboot" and
    .partition=="userdata" and .filesystem=="ext4" and .root_raw_bytes==8589934592 and
    .cohort_validation.final_filesystem_hashes_verified and .selinux_policy_contexts_verified and
    .independent_aosp_decoder_verified and .credentials_included==false and .device_private_data_included==false
' "$desktop/manifest.json" >/dev/null
jq -e --arg hash "$dtbo_sha" '
    .schema_version==1 and .dtbo_sha256==$hash and .common_dtbo and
    .reconstructed_flattened_source and .automatic_partition_writes==false
' "$desktop/dtbo-source-cohort.json" >/dev/null
[[ $(hash "$desktop/dtbo.img") == "$dtbo_sha" &&
   $(hash "$desktop/userdata.img") == "$(jq -er .root_sparse_sha256 "$desktop/manifest.json")" &&
   $(hash "$volumes/boot.img") == "$boot_sha" ]]
jq -e --arg hash "$boot_sha" --arg release "$release" --arg source "$source_commit" '
    .target_partition=="boot" and .bytes==96079872 and .sha256==$hash and
    .uboot_copr_build==11375440 and .kernel_copr_build==11404621 and
    .kernel_release==$release and .kernel_source_commit==$source and
    .handoff=="embedded kernel" and .reads_efi_storage==false
' "$volumes/uboot-boot.json" >/dev/null
jq -e --argjson super "$super_bytes" '
    .super_bytes==$super and .three_metadata_slots_verified and .logical_payloads_byte_matched and
    [.logical_volumes[] | [.name,.format,.bytes,.mount]] ==
    [["system_a","swap",8589934592,null],
     ["fedora_esp","vfat",536870912,"/boot/efi"],
     ["fedora_boot","ext4",2146435072,"/boot"]]
' "$volumes/manifest.json" >/dev/null
for marker in 'Fedora shim and GRUB loaded from the FAT volume.' \
              'GRUB loaded the signed Uke kernel payload from the ext4 volume.' \
              'The kernel reached systemd PID 1 in its initramfs.'; do
    grep -Fxq "$marker" "$volumes/qemu.log"
done

parent=${output%/*}
raw_reserve=$((userdata_bytes + 2147483648))
archive_reserve=$((2147483648 + $(stat -c %s "$desktop/userdata.img") + $(stat -c %s "$volumes/super.img") + 100663296))
(( $(df -PB1 "$parent" | awk 'NR==2{print $4}') >= raw_reserve &&
   $(df -PB1 "$parent" | awk 'NR==2{print $4}') >= archive_reserve ))
work=$(mktemp -d "$parent/.uboot-fastboot.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
simg2img "$desktop/userdata.img" "$work/userdata.raw"
[[ $(stat -c %s "$work/userdata.raw") == "$userdata_bytes" &&
   $(hash "$work/userdata.raw") == "$(jq -er .root_raw_sha256 "$desktop/manifest.json")" ]]
debugfs -R "dump /usr/lib/modules/$release/vmlinuz $work/vmlinuz" "$work/userdata.raw"
cmp -n "$(stat -c %s "$work/vmlinuz")" -i 0:12587008 "$work/vmlinuz" "$volumes/boot.img"
debugfs -R 'cat /etc/fstab' "$work/userdata.raw" |
    grep -Fx 'PARTLABEL=userdata / ext4 defaults,noatime,x-systemd.growfs 0 0'
unlink "$work/userdata.raw"
unlink "$work/vmlinuz"

for file in userdata.img dtbo.img; do ln -s "$desktop/$file" "$work/$file"; done
for file in boot.img super.img super_empty.img; do ln -s "$volumes/$file" "$work/$file"; done
cp "$profile/uboot-android-info.conf" "$work/android-info.txt"
cp "$profile/fastboot-info.txt" "$work/"

for file in boot.img dtbo.img super.img super_empty.img userdata.img; do
    jq -nc --arg file "$file" --arg sha "$(hash "$work/$file")" --argjson bytes "$(stat -Lc %s "$work/$file")" \
        '{key:$file,value:{sha256:$sha,stored_bytes:$bytes}}'
done > "$work/images.jsonl"
jq --slurpfile boot "$volumes/uboot-boot.json" --slurpfile layout "$volumes/manifest.json" \
    --slurpfile dtbo "$desktop/dtbo-source-cohort.json" --slurpfile images "$work/images.jsonl" '
    . + {artifact_kind:"uke-uboot-singleboot-fastboot",installation:"fastboot update",
        targets:["super","userdata","dtbo_active","boot_active"],
        device_profile:"POCO Pad X1 512 GB with compatible installed vendor_boot and vbmeta",
        replaces_existing_userdata:true,replaces_existing_super:true,
        desktop_boot_sha256:.boot_sha256,boot_sha256:$boot[0].sha256,boot_bytes:$boot[0].bytes,
        images:($images|from_entries),boot_partition:$boot[0],
        logical_volumes:$layout[0].logical_volumes,dtbo_source:$dtbo[0],
        firmware_boot_tested:false,physical_installation_tested:false}
' "$desktop/manifest.json" > "$work/manifest.json"

[[ -r /usr/share/zoneinfo/Europe/Istanbul ]]
archive="fedora-rawhide-uke-kde-plasma-$(TZ=Europe/Istanbul date +%d%m%y-%H%M).zip"
cat > "$work/README.txt" <<TEXT
Fedora Rawhide KDE Plasma, Zsh, ext4 and $release
POCO Pad X1 512 GB (uke), unlocked bootloader and matching installed vendor_boot
and vbmeta. Use the companion Uke Fastboot 37 Linux host RPM for bootloaders that
prefix partition sizes with whitespace.

The update replaces super and userdata and writes the active slot's DTBO and
boot. Back up Android and Fedora data before installing. Keep the matching
stock package and a verified restoration path.

  /usr/libexec/uke-fastboot-host/fastboot update ./$archive

U-Boot starts the embedded Fedora kernel. The EFI and ext4 boot volumes inside
super are for boot development. The stock bootloader and the installed Android
verification metadata remain in use. The EFI loader and separate ext4 boot
volume passed a VM test. Physical installation of this package is unverified.
TEXT
entries=(android-info.txt fastboot-info.txt README.txt manifest.json boot.img dtbo.img super.img super_empty.img userdata.img)
(
    cd "$work"
    sha256sum "${entries[@]}" > SHA256SUMS
    zip -q -1 "$archive" "${entries[@]}" SHA256SUMS
    unzip -tq "$archive"
    printf '%s\n' "${entries[@]}" SHA256SUMS | sort | cmp - <(unzip -Z -1 "$archive" | sort)
    sha256sum "$archive" > archive.sha256
)
mkdir "$output"
mv "$work/$archive" "$output/"
mv "$work/archive.sha256" "$output/SHA256SUMS"
printf '%s\n' "$archive"

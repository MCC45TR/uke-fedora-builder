#!/usr/bin/env bash
# Exercise the split EFI and ext4 boot volumes with signed Fedora boot files.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ ( $# == 4 || $# == 5 ) && -f $1 && -f $2 && -f $3 && ! -e $4 ]]
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
kernel=$(realpath "$1")
grub=$(realpath "$2")
shim=$(realpath "$3")
output=$(realpath -m "$4")
work=$(mktemp -d "${output%/*}/.fedora-efi-fixture.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
source "$repo/src/public/root-kernel-signatures.sh"
public_root_kernel_signatures "$repo/configs/keys/fedora-46.asc" "$work/fedora-trust" "$grub" "$shim"
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --max-filesize 32768 \
    https://download.copr.fedorainfracloud.org/results/mcc45tr/uke-linux-unstable/pubkey.gpg \
    -o "$work/unstable.asc"
[[ $(gpg --show-keys --with-colons "$work/unstable.asc" | awk -F: '$1=="fpr"{print $10;exit}') == \
   2204A661EA630A5303500085538797E72A3E4ECA ]]
public_root_kernel_signatures "$work/unstable.asc" "$work/uke-trust" "$kernel"
release=7.3.6-35-unstable
[[ $(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$kernel") == \
   senemos-uke-linux-kernel-mainline-unstable-core-7.3.6-35.fc46.aarch64 ]]
mkdir -p "$work/uefi/EFI/"{BOOT,fedora} "$work/boot/loader/entries" "$work/rpm-files"
extract() { rpm2cpio "$1" | cpio -i --quiet --to-stdout "./$2"; }
for package in "$grub" "$shim"; do
    (cd "$work/rpm-files"; rpm2cpio "$package" | cpio -idm --quiet --no-absolute-filenames './usr/lib/efi/*')
done
cp "$work/rpm-files/usr/lib/efi/grub2/1:2.12-88.fc46/EFI/fedora/grubaa64.efi" "$work/uefi/EFI/fedora/"
cp "$work/rpm-files/usr/lib/efi/shim/16.1-7/EFI/BOOT/BOOTAA64.EFI" "$work/uefi/EFI/BOOT/"
[[ -s $work/uefi/EFI/fedora/grubaa64.efi && -s $work/uefi/EFI/BOOT/BOOTAA64.EFI ]]
ln "$work/uefi/EFI/fedora/grubaa64.efi" "$work/uefi/EFI/BOOT/grubaa64.efi"
extract "$kernel" "usr/lib/modules/$release/vmlinuz" > "$work/boot/vmlinuz-$release"
[[ -s $work/boot/vmlinuz-$release ]]
printf 'Fedora GRUB read the separate EXT4 boot volume\n' > "$work/boot/uefi-readback.txt"
printf 'title Fedora Uke\nversion %s\nlinux /vmlinuz-%s\noptions root=PARTLABEL=userdata rw\n' \
    "$release" "$release" > "$work/boot/loader/entries/fedora-uke.conf"
cat > "$work/uefi/EFI/fedora/grub.cfg" <<'CFG'
search --no-floppy --label --set=root FEDORA_BOOT
cat /uefi-readback.txt
if linux /vmlinuz-7.3.6-35-unstable console=ttyAMA0 earlycon; then
    echo FEDORA_EXT4_KERNEL_LOADED
    boot
else
    halt
fi
CFG
cp "$work/uefi/EFI/fedora/grub.cfg" "$work/uefi/EFI/BOOT/grub.cfg"
bash "$repo/src/image/compose-fedora-boot-volumes.sh" "$work/uefi" "$work/boot" "$output"
if [[ $# == 5 ]]; then
    uboot=$(realpath "$5")
    public_root_kernel_signatures "$work/unstable.asc" "$work/uke-trust" "$uboot"
    [[ $(rpm --dbpath "$work/uke-trust" -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$uboot") == \
       uke-u-boot-ramboot-2026.10-8.fc46.aarch64 ]]
    extract "$uboot" usr/share/uke-u-boot-ramboot/uke-u-boot-ramboot.img > "$work/uboot.img"
    extract "$kernel" "usr/lib/senemos/kernel-updates/$release/userdata.img" > "$work/userdata-boot.img"
    extract "$kernel" "usr/share/senemos/uke/$release/source-commit" > "$work/source-commit"
    source_commit=$(<"$work/source-commit")
    [[ $source_commit == 717f7d6c8fd26d3c066f936101b8c2011391cbf2 ]]
    cmp -n "$(stat -c %s "$work/boot/vmlinuz-$release")" -i 0:4096 \
        "$work/boot/vmlinuz-$release" "$work/userdata-boot.img"
    bash "$repo/src/image/pack-uke-fedora-handoff.sh" "$work/uboot.img" \
        0f1d854508c6ab6f9d4a78bf50527e4da6c5709b80eaed3726756bf0096a9071 \
        "$work/userdata-boot.img" a3f877a20c9ac30e57442b68d3d94a464487886bd46402ea754b127d329366ec \
        "$output/boot.img"
    boot_sha=$(sha256sum < "$output/boot.img")
    [[ ${boot_sha%% *} == 90acedcc2de62ae3063734347e5c77de83a9e730fc630e2e9b377da61a9f8a0b ]]
    jq -nc --arg release "$release" --arg source "$source_commit" --arg sha "${boot_sha%% *}" \
        --argjson bytes "$(stat -c %s "$output/boot.img")" '{
            target_partition:"boot",file:"boot.img",sha256:$sha,bytes:$bytes,
            uboot_version:"2026.10-8",uboot_copr_build:11375440,kernel_copr_build:11404621,
            kernel_release:$release,kernel_source_commit:$source,
            handoff:"embedded kernel",reads_efi_storage:false,
            physical_combined_image_tested:false
        }' > "$output/uboot-boot.json"
    (cd "$output"; sha256sum boot.img uboot-boot.json >> SHA256SUMS)
fi
if [[ ${UKE_QEMU_EFI:-} ]]; then
    simg2img "$output/super.img" "$work/super.raw"
    lpunpack -p fedora_esp "$work/super.raw" "$work"
    lpunpack -p fedora_boot "$work/super.raw" "$work"
    status=0
    timeout --kill-after=2s 60s qemu-system-aarch64 -M virt -cpu cortex-a72 -m 1536 \
        -bios "$UKE_QEMU_EFI" -display none -monitor none -serial stdio \
        -drive "file=$work/fedora_esp.img,format=raw,if=none,id=esp,readonly=on" \
        -device virtio-blk-pci,drive=esp,bootindex=1 \
        -drive "file=$work/fedora_boot.img,format=raw,if=none,id=boot,readonly=on" \
        -device virtio-blk-pci,drive=boot,bootindex=2 > "$work/qemu.log" 2>&1 || status=$?
    if [[ $status != 0 && $status != 124 ]] ||
       ! grep -aFq 'Fedora GRUB read the separate EXT4 boot volume' "$work/qemu.log" ||
       ! grep -aFq 'FEDORA_EXT4_KERNEL_LOADED' "$work/qemu.log" ||
       ! grep -aFq 'comm=systemd;type=boot' "$work/qemu.log"; then
        tail -c 16000 "$work/qemu.log"
        exit 1
    fi
    printf '%s\n' 'Fedora shim and GRUB loaded from the FAT volume.' \
        'GRUB loaded the signed Uke kernel payload from the ext4 volume.' \
        'The kernel reached systemd PID 1 in its initramfs.' > "$output/qemu.log"
    cat "$output/qemu.log"
fi

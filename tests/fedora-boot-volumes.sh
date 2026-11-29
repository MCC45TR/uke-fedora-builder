#!/usr/bin/env bash
# Exercise the split EFI and ext4 boot volumes with signed Fedora boot files.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 4 && -f $1 && -f $2 && -f $3 && ! -e $4 ]]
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

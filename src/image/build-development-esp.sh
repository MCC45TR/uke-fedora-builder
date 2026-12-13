#!/usr/bin/env bash
# Run in an isolated packaging directory containing only verified inputs.
set -Eeuo pipefail
umask 077
# shellcheck disable=SC1091
source "$(dirname "$0")/../public/ext4-filesystem.sh"
abi=$1
uuid=$2
[[ $abi =~ ^[0-9][0-9a-zA-Z._-]+$ && -s Image && -s uke.dtb ]]
public_ext4_uuid_valid "$uuid"
for file in test.key test.crt candidate.efi BOOTAA64.EFI esp.raw readback.efi esp.img verify.raw; do
    [[ ! -e $file && ! -L $file ]]
done
trap 'rm -f test.key' EXIT
# The kernel RPM already embeds its initramfs. A fresh test key cannot prove
# trust in the tablet's EFI provider. It is never enrolled or exported.
openssl req -new -x509 -newkey rsa:3072 -nodes -days 1 -subj '/CN=Uke image qualification/' \
    -keyout test.key -out test.crt 2>/dev/null
ukify build --config=/dev/null --efi-arch=aa64 --stub=/usr/lib/systemd/boot/efi/linuxaa64.efi.stub \
    --linux Image --devicetree uke.dtb --cmdline="root=UUID=$uuid rw senemos.root=linux" \
    --uname "$abi" --os-release 'ID=fedora' --output candidate.efi
/usr/lib/systemd/systemd-sbsign sign --private-key=test.key --certificate=test.crt --output=BOOTAA64.EFI candidate.efi
sbverify --cert test.crt BOOTAA64.EFI
unlink test.key
truncate -s 512M esp.raw
mkfs.fat -F 32 -S 4096 -s 1 -n UKE_ESP esp.raw
mmd -i esp.raw ::/EFI ::/EFI/BOOT
mcopy -i esp.raw BOOTAA64.EFI ::/EFI/BOOT/
mcopy -i esp.raw ::/EFI/BOOT/BOOTAA64.EFI readback.efi
cmp BOOTAA64.EFI readback.efi
img2simg esp.raw esp.img
simg2img esp.img verify.raw
cmp esp.raw verify.raw

#!/usr/bin/env bash
# PC only. Start and reject candidates in separate disposable QEMU variable stores.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 5 && $(uname -m) == x86_64 && $3 =~ ^[0-9]+$ && $4 =~ ^[0-9]+$ ]]
pe=$(realpath -e "$1")
cert=$(realpath -e "$2")
firmware=$(realpath -e "$5")
bios=$firmware/QEMU_EFI.qemuvars.fd
template=$firmware/vars.secboot.json
[[ -f $bios && -f $template && -s $pe ]]
sbverify --cert "$cert" "$pe"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
# One EFI_CERT_X509_GUID list with one test certificate, confined to this VM.
openssl x509 -in "$cert" -outform DER -out test.der
hex32() { printf '%08x' "$1" | sed -E 's/(..)(..)(..)(..)/\4\3\2\1/'; }
len=$(stat -c %s test.der)
owner=bd9afa775903324dbd6028f4e78f0000
esl=a159c0a5e494a74a87b5ab155c2bf072$(hex32 "$((len+44))")00000000$(hex32 "$((len+16))")$owner$(xxd -p test.der | tr -d '\n')
[[ ${#esl} == $(((len+44)*2)) ]]
jq -e --arg db "$esl" '
    select(([.variables[]|select(.name=="db")]|length)==1 and
           any(.variables[];.name=="SecureBootEnable" and .data=="01")) |
    (.variables[] | select(.name=="db") | .data)=$db' "$template" >test.json
truncate -s 512M fat.raw
mkfs.fat -F 32 -S 4096 -s 1 -n UKE_TEST fat.raw
mmd -i fat.raw ::/EFI ::/EFI/BOOT
for mode in signed kernel initramfs; do
    cp "$pe" candidate.efi
    if [[ $mode != signed ]]; then
        at=$3
        if [[ $mode == initramfs ]]; then at=$4; fi
        byte=$(od -An -tu1 -j "$at" -N 1 "$pe")
        [[ -n $byte ]]
        printf '%b' "\\$(printf %03o "$((byte^1))")" | dd of=candidate.efi bs=1 seek="$at" conv=notrunc status=none
    fi
    mcopy -o -i fat.raw candidate.efi ::/EFI/BOOT/BOOTAA64.EFI
    cp test.json vars.json
    status=0
    # Bound the console capture. Never attach a host disk, network or tablet.
    timeout -k 2 20 qemu-system-aarch64 -machine virt,accel=tcg -cpu max -m 1024 -smp 1 \
        -nodefaults -display none -monitor none -serial stdio -no-reboot -nic none -bios "$bios" \
        -device uefi-vars-sysbus,jsonfile=vars.json,force-secure-boot=on \
        -drive file=fat.raw,if=none,format=raw,readonly=on,id=disk \
        -device virtio-blk-pci,drive=disk,logical_block_size=4096,physical_block_size=4096 \
        2>&1 | head -c 1048576 >console || status=$?
    [[ $status == 124 || $status == 0 ]]
    # Evaluate the same disk entry. A timeout, firmware shell or a different
    # boot option is never evidence of signature enforcement.
    boot=$(sed -nE 's/.*BdsDxe: loading (Boot[0-9A-Fa-f]{4}) .*Pci\(0x1,0x0\).*/\1/p' console)
    [[ $boot =~ ^Boot[0-9A-Fa-f]{4}$ ]]
    if [[ $mode == signed ]]; then
        grep -aF "BdsDxe: starting $boot " console
    else
        ! grep -aFq "BdsDxe: starting $boot " console || exit 1
        grep -aE "BdsDxe: failed to load $boot .*Access Denied.*Secure Boot" console
    fi
    printf 'QEMU verified EFI admission case %s\n' "$mode"
done

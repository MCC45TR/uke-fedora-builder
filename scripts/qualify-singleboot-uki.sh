#!/usr/bin/env bash
# PC-only qualification. The output is a PE file, never an Android boot image.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 5 ]] || { echo "Usage: $0 PRODUCTION TRUSTED_RPM_FINGERPRINT KEY CERT NEW_DIRECTORY" >&2; exit 2; }
scripts=$(cd "$(dirname "$0")" && pwd)
input=$(realpath -e "$1")
key=$(realpath -e "$3")
cert=$(realpath -e "$4")
out=$(realpath -m "$5")
[[ $2 =~ ^[A-F0-9]{40}$ && ! -e $out && ! -L $out && -s $cert && -s $key ]]
work=$(mktemp -d "${out%/*}/.uki.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir db result
[[ $(gpg --batch --homedir "$work/db" --show-keys --with-colons "$input/signing.asc" 2>/dev/null |
    awk -F: '$1=="pub"{p=1} $1=="fpr" && p{print $10;p=0}') == "$2" ]]
rpmkeys --dbpath "$work/db" --import "$input/signing.asc"
cores=("$input"/rpms/*-unstable-core-*.aarch64.rpm)
singles=("$input"/rpms/*-unstable-singleboot-*.aarch64.rpm)
[[ ${#cores[@]} == 1 && ${#singles[@]} == 1 ]]
core=${cores[0]} single=${singles[0]}
for rpm in "$core" "$single"; do
    rpmkeys --dbpath "$work/db" --checksig "$rpm" | grep -F 'digests signatures OK'
done
evr=$(rpm -qp --dbpath "$work/db" --qf '%{VERSION}-%{RELEASE}' "$core")
[[ $evr =~ ^7[.]3[.][0-9]+-[0-9]+[.]fc46$ ]]
abi=${evr%.fc46}-unstable
for role in core singleboot; do
    file=$core
    [[ $role == core ]] || file=$single
    [[ $(rpm -qp --dbpath "$work/db" --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$file") == "senemos-uke-linux-kernel-mainline-unstable-$role-$evr.aarch64" ]]
done
m=usr/lib/modules/$abi
s=usr/lib/senemos
u=$s/kernel-updates/$abi
dtb=$m/dtb/qcom/sm7675-xiaomi-uke.dtb
dtbo=$s/dtbo/dtbo.img
rpm2cpio "$core" | cpio -id --quiet "./$m/"{vmlinuz,config,System.map} "./$dtb" "./$u/"{manifest,userdata.img}
rpm2cpio "$single" | cpio -id --quiet "./$dtbo"
hash() { sha256sum < "$1" | cut -d' ' -f1; }
grep -Fxq "kernel_release=$abi" "$u/manifest"
grep -Fxq "userdata_kernel_sha256=$(hash "$m/vmlinuz")" "$u/manifest"
grep -Fxq "userdata_image_sha256=$(hash "$u/userdata.img")" "$u/manifest"
[[ $(stat -c %s "$u/userdata.img") == 100663296 ]]
cmp -n "$(stat -c %s "$m/vmlinuz")" -i 0:4096 "$m/vmlinuz" "$u/userdata.img"
[[ $(hash "$dtbo") == 74958f51ed384f86e542fefe42c2252c4f309339df5c0850287e983db89fcfda ]]
for opt in EFI EFI_STUB MODULE_SIG_FORCE; do grep -Fxq "CONFIG_$opt=y" "$m/config"; done
for id in xiaomi,uke qcom,sm7675; do strings "$dtb" | grep -Fx "$id" >/dev/null; done
cmdline=senemos.root=userdata
[[ $(dd if="$u/userdata.img" bs=1 skip=44 count=1536 status=none | tr -d '\0') == "$cmdline" ]]
ukify build --config=/dev/null --linux "$m/vmlinuz" --efi-arch=aa64 \
    --stub=/usr/lib/systemd/boot/efi/linuxaa64.efi.stub --cmdline="$cmdline" --uname "$abi" \
    --devicetree "$dtb" --section ".ukedtbo:@$dtbo" --os-release 'ID=fedora' --output unsigned.efi
pe=result/qualification.efi
/usr/lib/systemd/systemd-sbsign sign --private-key="$key" --certificate="$cert" --output="$pe" unsigned.efi
sbverify --cert "$cert" "$pe"
bytes=$(stat -c %s "$pe")
((bytes <= 96*1024*1024))
# Parse the generated ARM64 PE32+ directly, then read back the section bytes.
number() { od -An -tu"$2" -j "$3" -N "$2" "$1" | tr -d ' '; }
header=$(number "$pe" 4 60)
[[ $(number "$pe" 4 "$header") == 17744 && $(number "$pe" 2 "$((header+4))") == 43620 ]]
count=$(number "$pe" 2 "$((header+6))")
table=$((header+24+$(number "$pe" 2 "$((header+20))")))
declare -A offsets
printf %s "$cmdline" > cmdline
for ((i=0;i<count;i++)); do
    pos=$((table+i*40))
    name=$(dd if="$pe" bs=1 skip="$pos" count=8 status=none | tr -d '\0')
    case $name in
        .linux) src=$m/vmlinuz;; .dtb) src=$dtb;; .ukedtbo) src=$dtbo;; .cmdline) src=cmdline;;
        .text) src='';; *) continue;;
    esac
    [[ ! -v offsets[$name] ]]
    offset=$(number "$pe" 4 "$((pos+20))")
    offsets[$name]=$offset
    if [[ -n $src ]]; then
        size=$(number "$pe" 4 "$((pos+8))")
        [[ $(stat -c %s "$src") == "$size" ]]
        cmp -n "$size" -i "0:$offset" "$src" "$pe"
    fi
done
symbol() { awk -v n="$1" '$3==n{print "0x"$1}' "$m/System.map"; }
base=$(symbol _text)
start=$(( $(symbol __initramfs_start) - base ))
len=$(number "$m/vmlinuz" 8 "$(( $(symbol __initramfs_size) - base ))")
((start>0 && len>0 && start+len<$(stat -c %s "$m/vmlinuz")))
dd if="$m/vmlinuz" iflag=skip_bytes,count_bytes skip="$start" count="$len" bs=1M status=none | gzip -t
offsets[initramfs]=$((offsets[.linux]+start))
for part in .text .linux initramfs .dtb .ukedtbo .cmdline; do
    at=${offsets[$part]}
    [[ $part != .linux ]] || at=$((at+65536))
    cp --reflink=auto "$pe" modified.efi
    byte=$(number "$pe" 1 "$at")
    printf '%b' "\\$(printf %03o "$((byte^1))")" | dd of=modified.efi bs=1 seek="$at" conv=notrunc status=none
    if sbverify --cert "$cert" modified.efi >check.log 2>&1; then exit 1; fi
    grep -Ei 'hash mismatch|signature verification failed|digest mismatch' check.log >/dev/null || { cat check.log; exit 1; }
    echo "Rejected modified $part"
done
vm=false
if [[ -n ${UKE_TEST_EDK2_DIR:-} ]]; then
    [[ $UKE_TEST_EDK2_DIR == /* ]]
    "$scripts/test-uki-efi.sh" "$pe" "$cert" "$((offsets[.linux]+65536))" "${offsets[initramfs]}" "$UKE_TEST_EDK2_DIR"
    vm=true
fi
jq -n --argjson vm "$vm" --arg abi "$abi" --arg sha "$(hash "$pe")" --arg core "$(hash "$core")" --arg single "$(hash "$single")" \
    --arg dtbo "$(hash "$dtbo")" --arg dtb "$(hash "$dtb")" --arg kernel "$(hash "$m/vmlinuz")" \
    --arg cert "$(openssl x509 -in "$cert" -outform DER | sha256sum | cut -d' ' -f1)" \
    --argjson size "$bytes" --argjson initramfs "$len" \
    '{kernel:$abi,sha256:$sha,bytes:$size,embedded_initramfs_bytes:$initramfs,core_sha256:$core,singleboot_sha256:$single,
      rejected_mutations:["stub","kernel","embedded_initramfs","dtb","dtbo","cmdline"],
      kernel_sha256:$kernel,dtb_sha256:$dtb,dtbo_sha256:$dtbo,certificate_sha256:$cert,
      host_signature_verified:true,qemu_efi_admission_verified:$vm,physical_tested:false,efi_secure_boot_verified:false,flashable:false}' >result/qualification.json
mv -Tn result "$out"
[[ ! -d result ]]

#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Make a development initramfs only. No partition or boot image writes.
set -euo pipefail
umask 077
k=$(realpath -e "${1:?Senemos output}")
app=$(realpath -e "${2:?ARM64 recovery}")
font=$(realpath -e "${3:?Noto Sans}")
firmware=$(realpath -e "${4:?verified firmware directory}")
out=$(realpath -m "${5:?output .cpio.zst}")
sdk=${SENEMOS_ARM64_ROOT:?}
(cd "$k"; sha256sum -c SHA256SUMS)
# A paired build keeps the normal forced boot policy. Its second link
# pins exactly this archive and selects /init only on a digest match.
case "$#" in
  5) grep -qx '# CONFIG_INITRAMFS_FORCE is not set' "$k/config"
     grep -q '^CONFIG_CMDLINE="rdinit=/init ' "$k/config" ;;
  6) gen=$(realpath -e "$6")
     test -x "$gen"
     grep -qx 'CONFIG_INITRAMFS_FORCE=y' "$k/config"
     grep -qx 'CONFIG_CRYPTO_LIB_SHA256=y' "$k/config"
     grep -qx 'CONFIG_RD_ZSTD=y' "$k/config"
     grep -q '^CONFIG_CMDLINE="rdinit=/usr/lib/systemd/systemd ' "$k/config" ;;
  *) exit 2 ;;
esac
grep -qx 'CONFIG_MODULE_SIG_FORCE=y' "$k/config"
test ! -e "$out"
work=$(mktemp -d "$(dirname "$out")/.recovery.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir -p root/{bin,dev,proc,sys,tmp,system,usb,run,etc,lib,lib64}
# The file worker opens /system/home after dropping all root privileges.
# Permit traversal only. Never make private initramfs directories readable.
chmod 0711 root
printf 'ID=uke-recovery\n' >root/etc/initrd-release
mkdir root/run/uke-provision
# Only the separate signed installer carries an issuer key.
if [[ -n ${UKE_PROVISION_PUBLIC_KEY:-} ]]; then
  [[ $UKE_PROVISION_PUBLIC_KEY == /* ]]
  openssl pkey -pubin -in "$UKE_PROVISION_PUBLIC_KEY" -pubout -out root/etc/uke-provision.pem
  openssl pkey -pubin -in root/etc/uke-provision.pem -text -noout | grep -q '^ED25519 Public-Key:'
fi
mkdir root/usr
ln -s ../lib root/usr/lib
ln -s ../lib64 root/usr/lib64
ln -s ../bin root/usr/bin
bundle(){
 local path=$1 source=$2 lib
 if [[ -f root/$path ]];then return;fi
 cp -L "$source" "root/$path"
 readelf -h "root/$path" | grep -q 'Machine:.*AArch64'
 while read -r lib;do
   if [[ -f $sdk/usr/lib64/$lib ]];then bundle "lib64/$lib" "$sdk/usr/lib64/$lib"
   else bundle "lib/$lib" "$sdk/usr/lib/$lib";fi
 done < <(readelf -d "root/$path"|awk '/NEEDED/{gsub(/[][]/,"",$5); print $5}')
}
bundle init "$app"
# Contract with the versioned runtime loader in the pinned first stage.
printf "%s\n" "UKE-RUNTIME-V1 3.22.2" >root/.uke-runtime-base
test -x "$sdk/guest/usr/bin/uke-guest-shell"
cp -a "$sdk/guest" root/guest
# Move the signed preview codecs into the file worker's runtime, without
# a second copy in the RAM guest. Keep private directories non-traversable.
for lib in libwebp.so.7 libsharpyuv.so.0 libturbojpeg.so.0;do
    if [[ -e root/guest/usr/lib64/$lib ]];then
        mv "root/guest/usr/lib64/$lib" "root/lib64/$lib"
    fi
done
chmod 0711 root/lib64
bundle lib/ld-linux-aarch64.so.1 "$sdk/usr/lib/ld-linux-aarch64.so.1"
for cmd in e2fsck mke2fs mkswap kmod hwclock stty openssl rsync sha256sum tar zstd;do bundle bin/$cmd "$sdk/usr/bin/$cmd";done
bundle bin/cryptsetup "${CRYPTSETUP_ARM64:-$sdk/usr/bin/cryptsetup}"
install -m0644 "$sdk/etc/mke2fs.conf" root/etc/mke2fs.conf
ln -s kmod root/bin/modprobe
ln -s bin root/sbin
# The guest sees /usr through a read-only bind. Share only byte-identical
# stock libraries, never mutable data, executables or credentials. Keep the
# original guest mode for unprivileged users. newc carries the inode links.
for lib in root/lib64/*.so.*;do
  peer="root/guest/usr/lib64/${lib##*/}"
  if [[ -f $lib && ! -L $lib && -f $peer && ! -L $peer ]] &&
     [[ $(stat -c %a "$peer") == 755 ]] && cmp -s -- "$lib" "$peer";then
    ln -f -- "$peer" "$lib"
  fi
done
cp "$font" root/font.ttf
for vendor in csot tm;do
 path=qcom/uke/touch/$vendor/normal.bin
 install -Dm644 "$firmware/$path" "root/lib/firmware/$path"
done
for path in qca6750/wpss.{mdt,b00,b01,b02,b03,b04,b05,b06,b07,b08,b09,b10,b12} ath11k/WCN6750/hw1.0/{board,regdb}.bin; do
 test -s "$firmware/$path"
 install -Dm644 "$firmware/$path" "root/lib/firmware/$path"
done
abi=$(cat "$k/kernel.release")
tar --zstd -xf "$k/modules.tar.zst" -C root
depmod -b root -F "$k/System.map" "$abi" 2>depmod.log
cat >root/modules <<'MODULES'
qcom-spmi-temp-alarm
qcom-spmi-adc5-gen3
qcom-spmi-adc-tm5
qcom-pon
nvmem_qcom-spmi-sdam
qcom_rng
qcom-pbs
qcom-cpucp-mbox
qrtr
qrtr-smd
qcom_pd_mapper
qcom-smp2p-switch
icc-osm-l3
rtc-pm8xxx
lmh
thermal-generic-adc
qcom-bcl-hwmon
uke-ocp
llcc-qcom
qcom_ice
dm-crypt
phy-qcom-qmp-ufs
ufs-qcom
gpi
gpio-shared-proxy
i2c-qcom-geni
spi-geni-qcom
qcom_glink_smem
pmic_glink
aux-bridge
aux-hpd-bridge
wcd939x-uke-typec
phy-qcom-qmp-combo
pmic_glink_altmode
dispcc-sm8550
ktz8866
panel-xiaomi-o82
msm
nt36532-uke-touch
ucsi_glink
qcom_battmgr
socinfo
system_heap
nvmem-reboot-mode
fastrpc
uke-ssc
leds-qcom-flash
phy-msm-snps-eusb2-uke
repeater-qti-pmic-eusb2-uke
dwc3-qcom
libcomposite
usb_f_fs
usb_f_mass_storage
usb_f_acm
uas
vfat
exfat
zram
MODULES
printf "%s\n" qrtr-smd qcom_q6v5_pas ath11k_ahb >root/network-modules
while read -r mod;do
 modprobe --dirname "$work/root" --set-version "$abi" --show-depends "$mod" >>deps
done < <(cat root/modules root/network-modules)
awk '$1=="insmod"{print $2}' deps | sort -u >required
test -s required
while read -r path;do
  [[ $path == "$work/root/lib/modules/$abi/"* || $path == "$work/root/usr/lib/modules/$abi/"* ]]
  [[ $(modinfo -F vermagic "$path") == "$abi "* && -n $(modinfo -F signer "$path") ]]
done <required
# Modules outside this dependency closure are never requested in recovery.
while read -r file;do
  if ! grep -Fqx "$work/$file" required && ! grep -Fqx "$work/root/usr/${file#root/}" required;then rm -- "$file";fi
done < <(find root/lib/modules -name "*.ko")
depmod -b root -F "$k/System.map" "$abi" 2>>depmod.log
while read -r mod;do modprobe --dirname "$work/root" --set-version "$abi" --show-depends "$mod" >/dev/null;done < <(cat root/modules root/network-modules)
if grep -Ei 'python|libQt|libX11|wayland' < <(find root);then exit 1;fi
cd root
find . -exec touch -h -d "@${SOURCE_DATE_EPOCH:-0}" {} +
{
  # The matched path skips the embedded root including its console node.
  if [[ -n ${gen:-} ]]; then
    printf "%s\n" "dir /dev 0755 0 0" "nod /dev/console 0600 0 0 c 5 1" > "$work/console.list"
    "$gen" -t 0 "$work/console.list"
  fi
  # Put the two signed images in one compression window. Keep separate
  # inodes, ownership and modes for PID 1 and the unprivileged guest.
  test -f init && test ! -L init && test ! -L guest/usr/bin/uke-guest-shell
  cmp init guest/usr/bin/uke-guest-shell
  [[ $(stat -c %a init) == 700 && $(stat -c %a guest/usr/bin/uke-guest-shell) == 755 ]]
  [[ ! init -ef guest/usr/bin/uke-guest-shell ]]
  {
    find . ! -path ./init ! -path ./guest/usr/bin/uke-guest-shell -print0 | LC_ALL=C sort -z
    printf '%s\0' ./init ./guest/usr/bin/uke-guest-shell
  } | cpio --reproducible --null -o -H newc --owner=0:0
} | zstd -T1 -19 --long=25 -q -o "$work/output"
mv -n "$work/output" "$out"
sha256sum "$out"

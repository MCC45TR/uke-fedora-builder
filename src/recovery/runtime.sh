#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Build the kernel-independent Uke Recovery runtime archive natively on an
# ARM64 Fedora build root. Modules and firmware are added on the device for
# the target kernel (recovery --compose). No partition or boot image writes.
set -euo pipefail
umask 022
export LC_ALL=C
here=$(dirname "$(realpath "$0")")
app=$(realpath -e "${1:?ARM64 recovery}")
font=$(realpath -e "${2:?Noto Sans}")
out=$(realpath -m "${3:?output directory}")
# Host checks may name an ARM64 sysroot and a user-mode emulator instead.
sys=${UKE_RUNTIME_SYSROOT:-}
run=${UKE_RUNTIME_EMULATOR:-}
if [[ -z $sys ]]; then test "$(uname -m)" = aarch64; fi
test ! -e "$out"
mkdir -p "$out"
work=$(mktemp -d "$out/.runtime.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
root=$work/root
mkdir -p "$root"/{bin,proc,sys,tmp,system,usb,run,etc,lib,lib64}
printf 'ID=uke-recovery\n' >"$root/etc/initrd-release"
mkdir "$root/run/uke-provision"
mkdir "$root/usr"
ln -s ../lib "$root/usr/lib"
ln -s ../lib64 "$root/usr/lib64"
ln -s ../bin "$root/usr/bin"
bundle(){
 local path=$1 source=$2 lib
 if [[ -f $root/$path ]];then return;fi
 cp -L "$source" "$root/$path"
 readelf -h "$root/$path" | grep -q 'Machine:.*AArch64'
 while read -r lib;do
   if [[ -f $sys/usr/lib64/$lib ]];then bundle "lib64/$lib" "$sys/usr/lib64/$lib"
   else bundle "lib/$lib" "$sys/usr/lib/$lib";fi
 done < <(readelf -d "$root/$path"|awk '/NEEDED/{gsub(/[][]/,"",$5); print $5}')
}
bundle init "$app"
guest_machine=AArch64
source "$here/guest-runtime.sh"
# The paired image producer takes guest/ and the signed executable from
# this archive. Carry the codecs across this boundary with the stock ELF set.
for codec in libturbojpeg.so.0 libwebp.so.7;do
    bundle "lib64/$codec" "$sys/usr/lib64/$codec"
    guest_bundle "usr/lib64/$codec" "$sys/usr/lib64/$codec"
done
bundle lib/ld-linux-aarch64.so.1 "$sys/usr/lib/ld-linux-aarch64.so.1"
for cmd in e2fsck mke2fs mkswap kmod hwclock stty openssl rsync sha256sum tar zstd cryptsetup;do
 if [[ $cmd == cryptsetup && -n ${UKE_RUNTIME_CRYPTSETUP:-} ]]; then bundle bin/cryptsetup "$UKE_RUNTIME_CRYPTSETUP"
 elif [[ -n $sys ]]; then bundle "bin/$cmd" "$sys/usr/bin/$cmd"
 else bundle "bin/$cmd" "$(command -v "$cmd")";fi
done
install -m0644 "$sys/etc/mke2fs.conf" "$root/etc/mke2fs.conf"
ln -s kmod "$root/bin/modprobe"
ln -s bin "$root/sbin"
cp "$font" "$root/font.ttf"
# One module list, shared with the paired kernel workflow in initramfs.sh.
sed -n "/^cat >root\/modules <<'MODULES'$/,/^MODULES$/p" "$here/initramfs.sh" | sed '1d;$d' >"$root/modules"
sed -n 's/^printf "%s\\n" \(.*\) >root\/network-modules$/\1/p' "$here/initramfs.sh" | tr ' ' '\n' >"$root/network-modules"
test "$(wc -l <"$root/modules")" -ge 40
test "$(wc -l <"$root/network-modules")" = 3
if grep -Ei 'python|libQt|libX11|wayland' < <(find "$root");then exit 1;fi
find "$root" -exec touch -h -d "@${SOURCE_DATE_EPOCH:-0}" {} +
${run:+"$run" -L "$sys"} "$app" --runtime-archive "$root" "$out/runtime.cpio.zst"
cp "$root/modules" "$root/network-modules" "$out/"
sha256sum "$out/runtime.cpio.zst"

#!/usr/bin/env bash
# Isolated Fedora ARM64 image worker only. Never install this script or a key on the tablet.
# The caller populates the worker with a verified, matching kernel RPM family.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 6 ]] || { echo "Usage: $0 ABI ROOT_UUID FILESYSTEM SIGNING_KEY CERTIFICATE OUTPUT_DIRECTORY" >&2; exit 2; }
[[ -f /.uke-efi-worker && $(uname -m) == aarch64 && $EUID == 0 && ! -e /proc/device-tree ]]
abi=$1 uuid=$2 fs=$3
[[ $abi =~ ^7[.]3[.][0-9]+-[1-9][0-9]*(-unstable)?$ ]]
[[ $uuid =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
case $fs in ext4) driver=EXT4_FS;; btrfs) driver=BTRFS_FS;; f2fs) driver=F2FS_FS;; xfs) driver=XFS_FS;; *) exit 2;; esac
key=$(realpath -e "$4")
cert=$(realpath -e "$5")
out=$(realpath -e "$6")
modules=/usr/lib/modules/$abi
dtb=$modules/dtb/qcom/sm7675-xiaomi-uke.dtb
[[ -s $dtb && -s $modules/vmlinuz && -d $out && ! -L $6 ]]
for feature in EFI_STUB MODULE_SIG_FORCE; do grep -qx "CONFIG_$feature=y" "$modules/config"; done
if grep -qx 'CONFIG_CMDLINE_FORCE=y' "$modules/config"; then
    echo 'This kernel forces its command line. UUID boot is unqualified.' >&2
    exit 1
fi
grep -Eq "^CONFIG_$driver=(m|y)$" "$modules/config"
stage=$(mktemp -d "$out/.pending.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
cd "$stage"
cmdline="root=UUID=$uuid rootfstype=$fs rw senemos.root=linux"
if [[ $fs == btrfs ]]; then cmdline+=' rootflags=subvol=@,compress=zstd'; fi
dracut --no-hostonly --no-hostonly-cmdline --no-early-microcode --filesystems "$fs" \
    --add rootfs-block --kver "$abi" "$stage/initrd"
lsinitrd initrd >contents
if grep -Ei '(/python[0-9.]*([/ ]|$)|[.]py[co]?([ ]|$))' contents; then exit 1; fi
if grep -qx "CONFIG_$driver=m" "$modules/config"; then grep -Eq "/${fs}[.]ko([.]|$)" contents; fi
ukify build --config=/dev/null --efi-arch=aa64 --stub=/usr/lib/systemd/boot/efi/linuxaa64.efi.stub \
    --linux "$modules/vmlinuz" --initrd initrd --devicetree "$dtb" --cmdline "$cmdline" \
    --uname "$abi" --os-release @/etc/os-release --output candidate.efi
/usr/lib/systemd/systemd-sbsign sign --private-key="$key" --certificate="$cert" --output=signed.efi candidate.efi
sbverify --cert "$cert" signed.efi
digest=$(sha256sum <signed.efi | cut -d' ' -f1)
name=uke-$abi-$digest.efi
mkdir ready
mv signed.efi "ready/$name"
jq -n --arg abi "$abi" --arg path "EFI/Linux/$name" --arg hash "$digest" --arg uuid "$uuid" --arg fs "$fs" \
    '{schema:1,abi:$abi,path:$path,sha256:$hash,root_uuid:$uuid,filesystem:$fs,activate:false,physical_tested:false}' >ready/update.json
sync -f ready
mv -Tn ready "$out/$digest"
[[ ! -e ready ]]
sync -f "$out"

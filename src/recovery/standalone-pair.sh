#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Host only. Prepare after the provisioning and proof links, immediately
# before the shared Fedora Image link. All tools, firmware and headers must
# be verified build inputs. Obtain APP_SHA256 from the verified signed RPM.
#
# standalone-pair.sh prepare TREE OUT NEW_PAIR APP APP_SHA256 FONT FW PIN_TOOL CARRIER HEADER_A HEADER_B
# The kernel producer applies patch 0063 to its private source, installs
# NEW_PAIR/uke-recovery-pin.h in init/ for the final link only, then runs
# standalone-pair.sh verify TREE OUT NEW_PAIR PIN_TOOL
#
# Neither command edits kernel inputs, signs images or accesses partitions.
set -euo pipefail
umask 077
export LC_ALL=C
die() { printf 'Recovery pair: %s\n' "$*" >&2; exit 1; }
hash() { sha256sum < "$1" | cut -d' ' -f1; }
check_archive() {
    local archive=$1/recovery.cpio.zst carrier=$1/recovery-v4.unsigned digest
    cmp -n "$(stat -c%s "$archive")" -i 4096:0 "$carrier" "$archive"
    # The paired packer emits a 512-byte gen_init_cpio console archive
    # before the newc root. Read PID 1 back without extracting any nodes.
    digest=$(zstd -qdc -- "$archive" | dd status=none bs=512 skip=1 iflag=fullblock |
        cpio --quiet -i --to-stdout init | sha256sum | cut -d' ' -f1)
    [[ $digest == "$(<"$1/application.sha256")" ]] || die "packed /init differs from the signed application"
}
case ${1:-} in
    prepare) [[ $# == 12 ]] || die "expected 11 prepare arguments" ;;
    verify)  [[ $# == 5 ]] || die "expected 4 verify arguments" ;;
    *) die "expected prepare or verify" ;;
esac
here=$(dirname "$(realpath -e -- "$0")")
tree=$(realpath -e -- "$2")
out=$(realpath -e -- "$3")
[[ ! -L $4 ]] || die "pair directory is a symlink"
pair=$(realpath -m -- "$4")
abi=$(<"$out/include/config/kernel.release")
[[ $abi =~ ^[0-9]+\.[0-9]+\.[0-9]+-[1-9][0-9]*-(unstable|senemos-development)$ ]] || die "production ABI required"
modules=$out/boot-modules/lib/modules/$abi
certificate=$out/certs/signing_key.x509
for option in CMDLINE_FORCE INITRAMFS_FORCE MODULE_SIG_FORCE CRYPTO_LIB_SHA256 RD_ZSTD; do
    grep -Fxq "CONFIG_$option=y" "$out/.config" || die "missing $option"
done
grep -q '^CONFIG_CMDLINE="rdinit=/usr/lib/systemd/systemd root=PARTLABEL=linux .* senemos.boot=shared-v1"$' "$out/.config" ||
    die "expected the shared Fedora command line"

if [[ $1 == verify ]]; then
    image=$out/arch/arm64/boot/Image
    (cd "$pair"; sha256sum --strict -c SHA256SUMS)
    check_archive "$pair"
    cmp "$pair/kernel.release" "$out/include/config/kernel.release"
    cmp "$pair/signing_key.x509" "$certificate"
    cmp "$pair/config" "$out/.config"
    "$5" "$pair/recovery.cpio.zst" | cmp - "$pair/uke-recovery-pin.h"
    cmp "$pair/uke-recovery-pin.h" "$tree/init/uke-recovery-pin.h"
    cmp "$out/boot-initramfs.cpio.gz" "$out/usr/initramfs_inc_data"
    # The QEMU witness also uses the systemd path. Check the Uke guard
    # and shared boot selector from the regular Fedora root as well.
    gzip -dc "$out/boot-initramfs.cpio.gz" | cpio -it --quiet | awk '
        $0 == "usr/lib/systemd/systemd" { systemd++ }
        $0 == "usr/libexec/uke-root-guard" { guard++ }
        $0 == "usr/libexec/uke-boot-selector" { selector++ }
        END { exit (systemd != 1 || guard != 1 || selector != 1) }
    '
    grep -Fxq "CONFIG_INITRAMFS_SOURCE=\"$out/boot-initramfs.cpio.gz\"" "$out/.config"
    grep -aFq 'Uke: verified recovery ramdisk, skipping embedded root' "$image"
    # Check the exact linked digest and the ordinary compressed root in Image.
    # Perl is already required on the build host for extract-module-sig.pl.
    perl -0777 -e '
        my $pin = pack "H*", shift;
        my ($image, $root) = (scalar <>, scalar <>);
        die "Missing recovery digest or Fedora root in Image\n"
            unless length($root) && index($image, $pin) >= 0 && index($image, $root) >= 0;
    ' "$(hash "$pair/recovery.cpio.zst")" "$image" "$out/boot-initramfs.cpio.gz"
    sha256sum "$image" "$pair/recovery-v4.unsigned"
    exit
fi

[[ ! -e $pair && -d $(dirname "$pair") ]] || die "new output directory required"
[[ ${SOURCE_DATE_EPOCH:-} =~ ^[0-9]+$ && $6 =~ ^[0-9a-f]{64}$ ]] || die "expected build epoch and application digest"
[[ -f $5 && ! -L $5 && $(hash "$5") == "$6" ]] || die "application digest mismatch"
[[ -z ${UKE_PROVISION_PUBLIC_KEY:-} ]] || die "provisioning keys belong to the separate installer"
work=$(mktemp -d "$(dirname "$pair")/.pair.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
export TMPDIR=$work
result=$work/result
kernel=$work/input
dest=$work/stage/lib/modules/$abi
mkdir -p "$result" "$kernel" "$dest"
cp "$out/.config" "$result/config"
cp "$out/include/config/kernel.release" "$certificate" "$result/"
cp "$5" "$work/recovery"
[[ $(hash "$work/recovery") == "$6" ]]
printf '%s\n' "$6" > "$result/application.sha256"

# The production recipe has already compressed its signed module set.
# Adapt a private copy to initramfs.sh's uncompressed Senemos interface.
cp "$modules"/modules.{builtin,builtin.modinfo,order} "$dest/"
(
    cd "$modules"
    find kernel ! -type d -print0 | sort -z > "$work/list"
    while IFS= read -r -d '' path; do
        [[ $path =~ ^kernel/[[:alnum:]_./+-]+\.ko\.zst$ && -f $path && ! -L $path ]] ||
            die "unexpected module input"
        mkdir -p "$dest/${path%/*}"
        zstd -qdc -- "$path" > "$dest/${path%.zst}"
    done < "$work/list"
)
bash "$tree/native-profile/tests/kernel-module-signatures-contract.sh" "$tree" "$dest" "$result/signing_key.x509"
tar -C "$work/stage" --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner \
    -cf - lib | zstd -q -T1 -o "$kernel/modules.tar.zst"
cp "$result"/{config,kernel.release,signing_key.x509} "$out/System.map" "$kernel/"
(cd "$kernel"; sha256sum config kernel.release signing_key.x509 System.map modules.tar.zst > SHA256SUMS)
archive=$result/recovery.cpio.zst
"$here/initramfs.sh" "$kernel" "$work/recovery" "$7" "$8" "$archive" "$out/scripts/gen_init_cpio"
"$9" "$archive" > "$result/uke-recovery-pin.h"
"${10}" "${11}" "$archive" "$result/recovery-v4.unsigned"
"${10}" "${12}" "$archive" "$work/other.unsigned"
cmp "$work/other.unsigned" "$result/recovery-v4.unsigned"
check_archive "$result"
(cd "$result"; sha256sum application.sha256 config kernel.release signing_key.x509 \
    recovery.cpio.zst uke-recovery-pin.h recovery-v4.unsigned > SHA256SUMS)
mv -T --no-clobber "$result" "$pair"
[[ ! -e $result ]] || die "output collision"

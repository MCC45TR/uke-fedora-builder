#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Store the pinned Turnip library in a copy of the verified late-module image.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077

fail() { printf 'AxionOS Turnip storage: %s\n' "$*" >&2; exit 1; }
[[ $# == 6 && -f $1 && ! -L $1 && $2 =~ ^[0-9a-f]{64}$ &&
   -f $3 && ! -L $3 && -d $4 && -x $5 && ! -e $6 && ! -L $6 ]] ||
    fail 'expected VERIFIED_VENDOR_DLKM IMAGE_SHA256 TURNIP_RPM TURNIP_TRUST_DB VERITYSETUP NEW_OUTPUT'
source_image=$(realpath -e -- "$1")
source_rpm=$(realpath -e -- "$3")
trust=$(realpath -e -- "$4")
verity=$(realpath -e -- "$5")
output=$(realpath -m -- "$6")
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/turnip-storage.json

read -r package package_hash key library_hash library_bytes < <(jq -er '
    select(.schema_version == 1 and .source_path == "/vendor_dlkm/lib64/vulkan.freedreno.so" and
           .vendor_path == "/vendor/lib64/hw/vulkan.freedreno.so") |
    [.rpm_nevra,.rpm_sha256,.signing_key_fingerprint,.library_sha256,.library_bytes] | @tsv
' "$lock")
[[ $package_hash =~ ^[0-9a-f]{64}$ && $key =~ ^[0-9a-f]{40}$ &&
   $library_hash =~ ^[0-9a-f]{64}$ && $library_bytes =~ ^[1-9][0-9]*$ ]]
partition_bytes=$(jq -er '.stock_vendor_dlkm.partition_bytes' "$profile/logical-images.json")
epoch=$(jq -er '.filesystem_epoch' "$profile/logical-images.json")
[[ $epoch =~ ^[0-9]{1,10}$ && $(stat -c %s -- "$source_image") == "$partition_bytes" ]] ||
    fail 'unexpected vendor_dlkm image size'
work=$(mktemp -d -- "${output%/*}/.axion-turnip.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd "$work"
mkdir result modules-before modules-after

cp --reflink=auto -- "$source_rpm" turnip.rpm
printf '%s  turnip.rpm\n' "$package_hash" | sha256sum --check --strict --status ||
    fail 'unexpected Turnip RPM digest'
rpmkeys --dbpath "$trust" -Kv turnip.rpm > signatures
grep -Eq "^[[:space:]]+Header OpenPGP .+ signature, key fingerprint: $key: OK$" signatures &&
    grep -Eq "^[[:space:]]+Legacy OpenPGP .+ signature, key fingerprint: $key: OK$" signatures ||
    fail 'unexpected Turnip RPM signature'
if grep -Eq 'NOKEY|BAD|NOT OK' signatures; then fail 'unverified Turnip RPM'; fi
[[ $(rpm --dbpath "$trust" -qp --qf '%{EPOCHNUM} %{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' turnip.rpm) == "0 $package" ]] ||
    fail 'unexpected Turnip RPM identity'
rpm2cpio turnip.rpm | cpio --extract --to-stdout --quiet './usr/share/uke-gbos-turnip-android/libvulkan_freedreno.so' > turnip.so
[[ $(stat -c %s turnip.so) == "$library_bytes" ]] &&
    printf '%s  turnip.so\n' "$library_hash" | sha256sum --check --strict --status ||
    fail 'unexpected Turnip library bytes'
readelf -hW turnip.so > elf
grep -Eq '^  Class: +ELF64$' elf && grep -Eq '^  Machine: +AArch64$' elf &&
    grep -Eq '^  Type: +DYN ' elf || fail 'unexpected Turnip ELF'

image=$work/result/vendor_dlkm.img
cp --reflink=auto --sparse=always -- "$source_image" "$image"
chmod 0600 "$image"
printf '%s  %s\n' "$2" "$image" | sha256sum --check --strict --status ||
    fail 'verified vendor_dlkm digest does not match'
avbtool verify_image --image "$image" > before-avb.log 2>&1
avbtool info_image --image "$image" > avb-before
debugfs -R 'stat /lib64' "$image" > directory-info 2>&1
grep -Fq 'File not found' directory-info || fail 'vendor_dlkm already has a lib64 directory'
debugfs -R 'rdump /lib/modules modules-before' "$image" 2>> debugfs.log
[[ -s modules-before/modules/modules.sha256 ]] || fail 'missing verified late modules'
(cd modules-before/modules; sha256sum --check --strict --status modules.sha256)

printf 'u:object_r:vendor_file:s0\0' > directory.context
printf 'u:object_r:same_process_hal_file:s0\0' > library.context
{
    printf 'set_current_time @%s\n' "$epoch"
    cat <<'EDITS'
mkdir /lib64
ea_set -f directory.context /lib64 security.selinux
set_inode_field /lib64 uid 0
set_inode_field /lib64 gid 0
set_inode_field /lib64 mode 040755
write turnip.so /lib64/vulkan.freedreno.so
ea_set -f library.context /lib64/vulkan.freedreno.so security.selinux
set_inode_field /lib64/vulkan.freedreno.so uid 0
set_inode_field /lib64/vulkan.freedreno.so gid 0
set_inode_field /lib64/vulkan.freedreno.so mode 0100644
EDITS
} > edits
debugfs -w -f edits "$image" >> debugfs.log 2>&1
debugfs -R 'dump /lib64/vulkan.freedreno.so readback.so' "$image" 2>> debugfs.log
cmp -s -- turnip.so readback.so || fail 'Turnip image bytes do not match'
for file in directory library; do
    path=/lib64
    mode='directory +Mode: +0755'
    if [[ $file == library ]]; then
        path+=/vulkan.freedreno.so
        mode='regular +Mode: +0644'
    fi
    debugfs -R "ea_get -f readback.context $path security.selinux" "$image" 2>> debugfs.log
    cmp -s -- "$file.context" readback.context || fail "unexpected SELinux label at $path"
    debugfs -R "stat $path" "$image" > inode 2>> debugfs.log
    grep -Eq "Type: $mode " inode && grep -Eq 'User: +0 +Group: +0 ' inode ||
        fail "unexpected mode or ownership at $path"
    rm -- readback.context
done
debugfs -R 'rdump /lib/modules modules-after' "$image" 2>> debugfs.log
diff -qr -- modules-before modules-after || fail 'late module contents changed'
e2fsck -fn "$image" > e2fsck.log 2>&1
source "$here/refresh-uke-axion-verity.sh"
refresh_verity "$image" vendor_dlkm > refresh.log 2>&1
avbtool info_image --image "$image" > avb-after
diff -q -- <(sed '/Root Digest:/d' avb-before) <(sed '/Root Digest:/d' avb-after) ||
    fail 'vendor_dlkm AVB geometry changed'

read -r image_hash _ < <(sha256sum "$image")
jq -n --slurpfile lock "$lock" --arg source_image_sha256 "$2" --arg sha256 "$image_hash" \
    --arg verity_root_digest "$(<vendor_dlkm.digest)" '
    {images:{"vendor_dlkm.img":{$sha256,$verity_root_digest}},
     turnip_storage:($lock[0] + {$source_image_sha256,$sha256,$verity_root_digest})}
' > result/turnip-storage.json
(cd result; sha256sum vendor_dlkm.img turnip-storage.json > SHA256SUMS)
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

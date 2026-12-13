#!/usr/bin/env bash
# Only a new regular file is attached to an isolated libguestfs appliance.
set -Eeuo pipefail
# shellcheck source=cohort.sh
# shellcheck disable=SC1091
source /builder/src/public/cohort.sh
cohort_identity /job/request.json /job/artifacts/kernel/kernel-info.json /job/artifacts/manifest.json
jq -e '.cohort_validation.kernel_modules_config_dt == "matched-producer-payload-bytes" and
  .cohort_validation.boot_kernel == "extracted-and-matched" and
  .cohort_validation.root_selector == "matched-fstab"' /job/artifacts/manifest.json >/dev/null
filesystem=$(jq -er .filesystem /job/request.json)
partition=$(jq -er .partition /job/request.json)
size=$(jq -er .size_mib /job/request.json)
case $filesystem in ext4|f2fs|xfs|btrfs) :;; *) exit 2;; esac
case $partition in linux|userdata) :;; *) exit 2;; esac
[[ $size =~ ^[1-9][0-9]{3,6}$ && ! -e /job/root.raw && -f /job/rootfs.tar ]]
# shellcheck source=root-metadata.sh
# shellcheck disable=SC1091
source /builder/src/public/root-metadata.sh
# shellcheck source=filesystem-commands.sh
# shellcheck disable=SC1091
source /builder/src/public/filesystem-commands.sh
# shellcheck source=guest-appliance.sh
# shellcheck disable=SC1091
source /builder/src/public/guest-appliance.sh
public_guest_appliance /job/filesystem-appliance
format=$(public_filesystem_format "$filesystem")
read_options=$(public_filesystem_ro_options "$filesystem")
# The appliance uses KVM when the container was given /dev/kvm; the image forces TCG otherwise.
if [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then unset LIBGUESTFS_BACKEND_SETTINGS; fi
cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
if [[ $filesystem == ext4 ]]; then
    if [[ -n ${UKE_IMAGE_TOOLS:-} ]]; then
        cp "$UKE_IMAGE_TOOLS/ext4-labels" /job/ext4-labels
    else
        c++ -std=c++20 -O2 -Wall -Wextra -Werror /builder/src/image/ext4-labels.cpp \
            -o /job/ext4-labels -lext2fs -lcom_err -lselinux
    fi
    # shellcheck source=ext4-filesystem.sh
    # shellcheck disable=SC1091
    source /builder/src/public/ext4-filesystem.sh
    public_ext4_populate /job/root.raw /job/root "$size" /job/ext4-labels
else
truncate -s "${size}M" /job/root.raw
[[ -f /job/root.raw && ! -L /job/root.raw ]]
if [[ $filesystem == btrfs ]]; then
    guestfish --rw --format=raw -a /job/root.raw <<GUEST > /job/btrfs-layout.txt
set-smp $cpus
set-memsize 2048
run
$format
mount /dev/sda /
btrfs-subvolume-create /@
btrfs-subvolume-list /
sync
umount-all
GUEST
    subvol=$(awk '$1=="btrfssubvolume_id:" {print $2}' /job/btrfs-layout.txt)
    [[ $subvol =~ ^[1-9][0-9]*$ ]]
    format="mount /dev/sda /
btrfs-subvolume-set-default $subvol /
umount-all
mount-options subvol=@,compress=zstd /dev/sda /"
else
    format+=$'\nmount /dev/sda /'
fi
guestfish --rw --format=raw -a /job/root.raw <<GUEST
set-smp $cpus
set-memsize 2048
run
$format
tar-in /job/rootfs.tar / xattrs:true selinux:true acls:true
sync
umount-all
GUEST
fi
# A separate read-only appliance verifies the populated image, not the staging tree.
guestfish --ro --format=raw -a /job/root.raw <<GUEST > /job/filesystem-readback.txt
set-smp $cpus
set-memsize 2048
run
vfs-type /dev/sda
vfs-label /dev/sda
mount-options $read_options /dev/sda /
statvfs /
getxattr /etc/passwd security.selinux
tar-out / /job/root-readback.tar numericowner:true xattrs:true acls:true excludes:lost+found
umount-all
GUEST
grep -Fx "$filesystem" /job/filesystem-readback.txt
grep -Fx UKE_LINUX /job/filesystem-readback.txt
grep -aF passwd_file_t /job/filesystem-readback.txt
# Ignore generated SELinux labels here; contents, owners, ACLs and capabilities must match.
if [[ -n ${UKE_IMAGE_TOOLS:-} ]]; then
    metadata_auditor=$UKE_IMAGE_TOOLS/compare-root-metadata
else
    metadata_auditor=/job/compare-root-metadata
    c++ -std=c++20 -O2 -Wall -Wextra -Werror /builder/src/image/compare-root-metadata.cpp -o "$metadata_auditor"
fi
public_root_compare /job/root /job/rootfs.tar /job/root-readback.tar /job "$metadata_auditor" \
    /job/artifacts "$(jq -er .desktop /job/request.json)"
[[ -s /job/artifacts/serialized-language-audit.json ]]
if [[ -n ${UKE_IMAGE_TOOLS:-} ]]; then cp "$UKE_IMAGE_TOOLS/android-sparse" /job/android-sparse
else c++ -std=c++20 -O2 -Wall -Wextra -Werror /builder/src/boot-pair/android-sparse.cpp -o /job/android-sparse; fi
/job/android-sparse encode /job/root.raw "/job/artifacts/$partition.img"
if jq -e '(.kernel_rpm_request // "") != ""' /job/request.json >/dev/null; then
    # Hosted runner: keep one decoder output at a time and discard verified tar copies.
    rm /job/rootfs.tar /job/root-readback.tar
    sha256sum /job/root.raw > /job/root.raw.sha256
    /job/android-sparse decode "/job/artifacts/$partition.img" /job/expanded.raw
    dd if=/job/root.raw bs=4M status=none | cmp - /job/expanded.raw
    rm /job/expanded.raw
    simg2img "/job/artifacts/$partition.img" /job/aosp-expanded.raw
    dd if=/job/root.raw bs=4M status=none | cmp - /job/aosp-expanded.raw
    rm /job/aosp-expanded.raw
else
# Both decoders and the raw-image hash read the same files; run them together.
sha256sum /job/root.raw > /job/root.raw.sha256 &
hash_pid=$!
(/job/android-sparse decode "/job/artifacts/$partition.img" /job/expanded.raw && dd if=/job/root.raw bs=4M status=none | cmp - /job/expanded.raw) &
ours_pid=$!
(simg2img "/job/artifacts/$partition.img" /job/aosp-expanded.raw && dd if=/job/root.raw bs=4M status=none | cmp - /job/aosp-expanded.raw) &
aosp_pid=$!
wait "$hash_pid"
wait "$ours_pid"
wait "$aosp_pid"
fi
if [[ $filesystem == ext4 ]]; then
    used=$(LC_ALL=C dumpe2fs -h /job/root.raw | awk '/^Block count:/ {blocks=$3} /^Free blocks:/ {free=$3} /^Block size:/ {size=$3} END {if (blocks<=free || !size || !free) exit 1; printf "%.0f", (blocks-free)*size}')
else
    used=$(awk '/^(b?f_)?frsize:/ {sz=$2} /^(f_)?blocks:/ {blocks=$2} /^(f_)?bfree:/ {free=$2}
    END {if (!sz || blocks<=free || !free) exit 1; printf "%.0f", (blocks-free)*sz}' /job/filesystem-readback.txt)
fi
jq --argjson used "$used" --arg fs "$filesystem" --arg raw "$(cut -d ' ' -f1 /job/root.raw.sha256)" --argjson bytes "$(stat -c %s /job/root.raw)" \
    --arg sparse "$(sha256sum "/job/artifacts/$partition.img" | cut -d ' ' -f1)" \
    --arg boot "$(sha256sum /job/artifacts/boot.img | cut -d ' ' -f1)" \
    --argjson boot_bytes "$(stat -c %s /job/artifacts/boot.img)" \
    '. + {root_raw_bytes:$bytes,root_used_bytes:$used,minimum_root_partition_bytes:$bytes,root_raw_sha256:$raw,root_sparse_sha256:$sparse,boot_sha256:$boot,boot_bytes:$boot_bytes,
      image_built:true,filesystem_contents_readback:true,filesystem_metadata_readback:true,selinux_relabel_performed:true,
      serialized_language_payload_verified:true,translated_documentation_included:true,
      selinux_policy_contexts_verified:($fs=="ext4"),
      sparse_roundtrip_verified:true,independent_aosp_decoder_verified:true,physical_boot_tested:false,hardware_tested:false}
      | .cohort_validation.final_filesystem_hashes_verified = true' \
    /job/artifacts/manifest.json > /job/manifest.tmp
mv /job/manifest.tmp /job/artifacts/manifest.json

boot_uuid_file=/job/root/usr/lib/senemos/shared-boot/boot-filesystem.uuid
if [[ -f $boot_uuid_file ]] && /job/ext4-labels supports-boot-context >/dev/null 2>&1; then
    bash /builder/src/public/shared-boot-filesystem.sh \
        /job/root /job/ext4-labels /job/artifacts/linux_boot.img
    jq --arg uuid "$(<"$boot_uuid_file")" \
        --arg sha "$(sha256sum /job/artifacts/linux_boot.img | cut -d ' ' -f 1)" \
        '. + {optional_linux_boot:{uuid:$uuid,sparse_sha256:$sha,expanded_bytes:536870912}}' \
        /job/artifacts/manifest.json > /job/manifest.tmp
    mv /job/manifest.tmp /job/artifacts/manifest.json
fi

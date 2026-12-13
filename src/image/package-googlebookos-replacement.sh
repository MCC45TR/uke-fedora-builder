#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'GooglebookOS replacement archive: %s\n' "$*" >&2; exit 1; }

usb_log=false
if [[ ${1:-} == --first-boot-usb ]]; then
    usb_log=true
    shift
fi
key_flags=()
if [[ ${1:-} == --hardware-wrapped-keys ]]; then
    key_flags=(--hardware-wrapped-keys)
    shift
fi
[[ $# == 7 ]] || fail "usage: ${0##*/} [--first-boot-usb] [--hardware-wrapped-keys] GEOMETRY_JSON BOOT_PAYLOADS LOGICAL_IMAGES SIGNING_KEY ROLLBACK_INDEX SNAPSHOT_RESERVE_BYTES NEW_ZIP"
[[ ! -e $7 && ! -L $7 && $7 == *.zip ]] || fail 'expected a new .zip output'
geometry=$(realpath -e -- "$1")
boot=$(realpath -e -- "$2")
logical=$(realpath -e -- "$3")
key=$(realpath -e -- "$4")
rollback=$5
reserve=$6
output=$(realpath -m -- "$7")
parent=${output%/*}
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ -d $parent ]] || fail 'output parent is missing'

work=$(mktemp -d -- "$parent/.gbos-replacement-zip.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
dump.erofs --cat --path=/etc/fstab.android-desktop "$logical/vendor.img" > "$work/vendor.fstab"
bash "$root/../device/googlebookos-uke-vendor-fstab.sh" --check "${key_flags[@]}" "$work/vendor.fstab" > "$work/allowlisted.fstab"
awk 'NF && $1 !~ /^#/' "$work/vendor.fstab" | cmp -s - "$work/allowlisted.fstab" ||
    fail 'vendor.img contains mounts outside the Uke contract'
bash "$root/googlebookos-fastboot-plan.sh" --replace-fedora "$geometry" "$work/payload"
payload=$work/payload
cp --reflink=auto -- "$boot/"{boot,init_boot,vendor_boot,dtbo}.img "$payload/"

unpack_bootimg --boot_img "$payload/vendor_boot.img" --out "$work/vendor-boot" > "$work/vendor-boot.info"
grep -Fxq 'vendor boot image header version: 4' "$work/vendor-boot.info" ||
    fail 'expected a header version 4 Uke vendor_boot image'
if [[ $usb_log == true ]]; then
    printf 'require unlocked=yes\n' >> "$payload/android-info.txt"
    unpack_bootimg --boot_img "$payload/boot.img" --out "$work/boot" > "$work/boot.info"
    grep -Fxq 'command line args: bootconfig rdinit=/gbos/first-boot-init' "$work/boot.info" ||
        fail 'boot image lacks the first boot USB entrypoint'
    gzip -dc "$work/vendor-boot/vendor_ramdisk00" | cpio -it --quiet > "$work/usb-files"
    for name in first-boot-init usb-capture usb-role busybox; do
        grep -Fxq "gbos/$name" "$work/usb-files" || fail "USB ramdisk lacks $name"
    done
    install -m755 "$root/../device/capture-googlebookos-first-boot.sh" "$payload/capture-first-boot.sh"
fi
bash "$root/inspect-dtbo-reference.sh" "$payload/dtbo.img" "$work/vendor-boot/dtb" > "$work/dt-cohort.json"
jq -e '
    .dtbo.entries as $overlays | .vendor_dtb_section.bases as $bases |
    ($overlays | length) == 1 and
    ($overlays[0] | .id == 0 and .revision == 0 and .custom == [0,0,0,0] and
        .root.model == "Qualcomm Technologies, Inc. Uke based on SM8635" and
        .root.compatible == ["qcom,cliffs-mtp","qcom,cliffs","qcom,mtp"] and
        .root.board_id_cells == [8,0]) and
    ($bases | map(.root.msm_id_cells)) == [[614,65536],[632,65536],[643,65536],[642,65536]] and
    ($bases | map(.root.compatible)) == [["qcom,cliffs"],["qcom,cliffs"],["qcom,cliffsp"],["qcom,cliffsp"]] and
    ($bases | all(.root.board_id_cells == [0,0])) and
    ($overlays[0].root.msm_id_cells | [range(0;length;2) as $i | .[$i:$i+2]] | sort) ==
        ($bases | map(.root.msm_id_cells) | sort)
' "$work/dt-cohort.json" >/dev/null || fail 'the DTBO and vendor boot bundle do not match the Uke ABL selectors'

read -r start bytes < <(jq -r '.dtbo.entries[0] | [.offset,.bytes] | @tsv' "$work/dt-cohort.json")
dd if="$payload/dtbo.img" of="$work/uke.dtbo" bs=65536 iflag=skip_bytes,count_bytes,fullblock \
    skip="$start" count="$bytes" status=none
read -r start bytes < <(jq -r '.vendor_dtb_section.bases[2] | [.offset,.bytes] | @tsv' "$work/dt-cohort.json")
dd if="$work/vendor-boot/dtb" of="$work/cliffs7p.dtb" bs=65536 iflag=skip_bytes,count_bytes,fullblock \
    skip="$start" count="$bytes" status=none
fdtoverlay -i "$work/cliffs7p.dtb" -o "$work/uke-applied.dtb" "$work/uke.dtbo" ||
    fail 'the Uke DTBO does not resolve against the fitted Cliffs7P base'

bash "$root/build-googlebookos-replacement-data.sh" "$geometry" "$work/data"
bash "$root/build-googlebookos-vbmeta.sh" "$geometry" "$payload" "$logical" "$key" "$rollback" "$work/avb"
bash "$root/build-googlebookos-super.sh" "$geometry" "$logical" "$reserve" "$work/super"

mv -- "$work/avb/"{vbmeta.img,vbmeta.digest,root.avbpubkey} "$payload/"
mv -- "$work/super/"{super.img,super-layout.json} "$payload/"
mv -- "$work/data/"{metadata,userdata}.img "$payload/"
jq --slurpfile dt "$work/dt-cohort.json" --argjson usb_log "$usb_log" --argjson wrapped "${#key_flags[@]}" '
    .archive_created = true | .boot_device_tree = {
        dtbo_sha256: $dt[0].dtbo.sha256,
        vendor_dtb_section_sha256: $dt[0].vendor_dtb_section.sha256,
        fitted_base_msm_id: $dt[0].vendor_dtb_section.bases[2].root.msm_id_cells[0]
    } | .storage_encryption = {
        fbe: true, metadata_encryption: true, hardware_wrapped_keys: ($wrapped == 1)
    } | if $usb_log then .first_boot_usb_log = {
        transport: "cdc-acm", product: "Uke GBOS first boot log", seconds: 180,
        host_collector: "capture-first-boot.sh", physical_verified: false
    } else . end
' "$payload/fastboot-plan.json" > "$work/manifest.json"
mv -- "$work/manifest.json" "$payload/fastboot-plan.json"
cat > "$payload/README.txt" <<'EOF'
Uke GooglebookOS Fedora replacement

This installation replaces the Fedora system, rescue in super and the
Fedora filesystem in userdata. Back up the files you need and retain a
working Fedora restoration archive before installation.

Use bootloader Fastboot and the client from the signed uke-fastboot-host
package. It normalizes partition-size replies from the Uke bootloader
before comparing them with the exact capacities in this ZIP. Pass the
absolute path to the archive.

    /usr/libexec/uke-fastboot-host/fastboot update /absolute/path/to/test.zip

Fastboot extracts super.img to a temporary file. Set TMPDIR to a
directory on a disk with enough free space for that image.
Keep the bootloader unlocked. On first boot, Android is configured to
format /data through vold using a fresh metadata-encryption key.
EOF
if [[ $usb_log == true ]]; then
    cat >> "$payload/README.txt" <<'EOF'

For the first boot, pass --skip-reboot before update. Extract
capture-first-boot.sh and start it on the Linux host immediately before
rebooting the tablet. Give it a new log filename. The CDC ACM device is
named Uke GBOS first boot log and
streams the retained kernel log plus new messages from Android init.
The USB endpoint provides no login. Logs before a failed USB handoff
can require a separate transport or a surviving pstore record.
EOF
fi

(
    cd -- "$payload"
    files=(README.txt android-info.txt boot.img dtbo.img fastboot-info.txt fastboot-plan.json
           init_boot.img metadata.img root.avbpubkey super-layout.json super.img userdata.img
           vbmeta.digest vbmeta.img vendor_boot.img)
    if [[ $usb_log == true ]]; then
        files+=(capture-first-boot.sh)
    fi
    sha256sum -- "${files[@]}" > SHA256SUMS
    du_bytes=$(du --apparent-size --block-size=1 --total -- "${files[@]}" | tail -n1 | cut -f1)
    available=$(df -B1 --output=avail -- "$payload" | tail -n1)
    ((available >= du_bytes + 1073741824)) || fail 'insufficient archive and operating space'
    zip -q -0 "$work/replacement.zip" "${files[@]}" SHA256SUMS
    unzip -tq "$work/replacement.zip"
)
mv -nT -- "$work/replacement.zip" "$output"
[[ ! -e $work/replacement.zip ]] || fail 'output archive appeared during the build'
sha256sum -- "$output"

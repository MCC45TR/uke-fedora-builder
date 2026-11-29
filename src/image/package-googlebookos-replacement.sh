#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'GooglebookOS replacement archive: %s\n' "$*" >&2; exit 1; }

[[ $# == 7 ]] || fail "usage: ${0##*/} GEOMETRY_JSON BOOT_PAYLOADS LOGICAL_IMAGES SIGNING_KEY ROLLBACK_INDEX SNAPSHOT_RESERVE_BYTES NEW_ZIP"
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
bash "$root/../device/googlebookos-uke-vendor-fstab.sh" "$work/vendor.fstab" > "$work/allowlisted.fstab"
awk 'NF && $1 !~ /^#/' "$work/vendor.fstab" | cmp -s - "$work/allowlisted.fstab" ||
    fail 'vendor.img contains mounts outside the Uke contract'
bash "$root/googlebookos-fastboot-plan.sh" --replace-fedora "$geometry" "$work/payload"
payload=$work/payload
cp --reflink=auto -- "$boot/"{boot,init_boot,vendor_boot,dtbo}.img "$payload/"

unpack_bootimg --boot_img "$payload/vendor_boot.img" --out "$work/vendor-boot" > "$work/vendor-boot.info"
grep -Fxq 'vendor boot image header version: 4' "$work/vendor-boot.info" ||
    fail 'expected a header version 4 Uke vendor_boot image'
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
jq --slurpfile dt "$work/dt-cohort.json" '
    .archive_created = true | .boot_device_tree = {
        dtbo_sha256: $dt[0].dtbo.sha256,
        vendor_dtb_section_sha256: $dt[0].vendor_dtb_section.sha256,
        fitted_base_msm_id: $dt[0].vendor_dtb_section.bases[2].root.msm_id_cells[0]
    }
' "$payload/fastboot-plan.json" > "$work/manifest.json"
mv -- "$work/manifest.json" "$payload/fastboot-plan.json"
cat > "$payload/README.txt" <<'EOF'
Uke GooglebookOS Fedora replacement

This installation replaces the Fedora system, rescue in super and the
Fedora filesystem in userdata. Back up the files you need and retain a
working Fedora restoration archive before installation.

Use bootloader Fastboot and run fastboot update with this ZIP.
Keep the bootloader unlocked. On first boot, Android is configured to
format /data through vold using a fresh metadata-encryption key.
EOF

(
    cd -- "$payload"
    files=(README.txt android-info.txt boot.img dtbo.img fastboot-info.txt fastboot-plan.json
           init_boot.img metadata.img root.avbpubkey super-layout.json super.img userdata.img
           vbmeta.digest vbmeta.img vendor_boot.img)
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

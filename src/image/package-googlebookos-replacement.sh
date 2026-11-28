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
bash "$root/build-googlebookos-replacement-data.sh" "$geometry" "$work/data"
bash "$root/build-googlebookos-vbmeta.sh" "$geometry" "$boot" "$logical" "$key" "$rollback" "$work/avb"
bash "$root/build-googlebookos-super.sh" "$geometry" "$logical" "$reserve" "$work/super"

payload=$work/payload
cp --reflink=auto -- "$boot/"{boot,init_boot,vendor_boot,dtbo}.img "$payload/"
mv -- "$work/avb/"{vbmeta.img,vbmeta.digest,root.avbpubkey} "$payload/"
mv -- "$work/super/"{super.img,super-layout.json} "$payload/"
mv -- "$work/data/"{metadata,userdata}.img "$payload/"
jq '.archive_created = true' "$payload/fastboot-plan.json" > "$work/manifest.json"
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

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Reconcile an AxionOS vendor_dlkm bundle with the already admitted core RPM.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 5 ]] || {
    printf 'Usage: %s VERIFIED_CORE BOOT_MODULES_RECEIPT LATE_BUNDLE BUNDLE_SHA256 NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
core=$(realpath -e -- "$1")
boot_receipt=$(realpath -e -- "$2")
bundle=$(realpath -e -- "$3")
bundle_sha=$4
output=$(realpath -m -- "$5")
[[ -f $core && -d $bundle && $bundle_sha =~ ^[a-f0-9]{64}$ && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123

read -r release boot < <(jq -er '
    select((.release_id | test("^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-unstable$")) and
        (.boot_sha256 | test("^[a-f0-9]{64}$"))) | [.release_id,.boot_sha256] | @tsv
' "$boot_receipt")
work=$(mktemp -d -- "${output%/*}/.verified-vendor-dlkm.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd "$work"
mkdir result rpm readback
for name in SHA256SUMS logical-overlay.json vendor_dlkm.img modules.sha256 modules.load modules.dep; do
    [[ -f $bundle/$name && ! -L $bundle/$name ]]
    cp --reflink=auto -- "$bundle/$name" "$name"
done
printf '%s  SHA256SUMS\n' "$bundle_sha" | sha256sum --check --strict --status
awk 'NF != 2 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ {exit 1} {print $2}' SHA256SUMS > bundle-files
sort bundle-files | cmp -- - <(printf '%s\n' logical-overlay.json modules.dep modules.load modules.sha256 vendor_dlkm.img)
sha256sum --check --strict --status SHA256SUMS
cmp -- "$profile/native-graphics-modules.load" modules.load
mapfile -t modules < modules.load
[[ $(stat -c %s -- vendor_dlkm.img) == "$(jq -er .stock_vendor_dlkm.partition_bytes "$profile/logical-images.json")" ]]

module_root=usr/lib/modules/$release
artifact=usr/share/senemos/uke/$release
members=("./$artifact/unified/unified-boot-manifest.json" "./$artifact/unified/modules.sha256"
         "./$artifact/unified/senemos-uke-unified.boot.img"
         "./$artifact/module-signing.x509" "./$module_root/modules.dep")
for name in "${modules[@]}"; do
    members+=("./$module_root/kernel/*/$name.zst")
done
(cd rpm; rpm2cpio "$core" | cpio -id --quiet "${members[@]}")
proof=rpm/$artifact/unified/unified-boot-manifest.json
inventory=rpm/$artifact/unified/modules.sha256
cert=rpm/$artifact/module-signing.x509
ota=$(jq -er .ota_sha256 "$profile/logical-images.json")
read -r inventory_sha certificate_sha < <(jq -er --arg release "$release" --arg boot "$boot" --arg ota "$ota" '
    select(.release_id == $release and .boot.boot_sha256 == $boot and .android_bootstrap.ota_sha256 == $ota) |
    [.module_inventory_sha256,.module_certificate_sha256] |
    select(all(.[]; test("^[a-f0-9]{64}$"))) | @tsv
' "$proof")
printf '%s  %s\n' "$inventory_sha" "$inventory" "$certificate_sha" "$cert" \
    "$boot" "rpm/$artifact/unified/senemos-uke-unified.boot.img" | sha256sum --check --strict --status
awk '
    function basename(path) { sub(/^.*\//,"",path); sub(/\.zst$/,"",path); return path }
    NR == FNR { names[$1] = FNR; next }
    {
        sub(/:$/, "", $1)
        name = basename($1)
        if (!(name in names)) next
        if (seen[name]++) exit 1
        printf "%s:", name
        for (i=2; i<=NF; i++) {
            dep = basename($i)
            if (!(dep in names) || names[dep] >= names[name]) exit 1
            printf " %s", dep
        }
        print ""
    }
    END { if (length(names) != length(seen)) exit 1 }
' modules.load "rpm/$module_root/modules.dep" | cmp -- modules.dep -

# The vendor_dlkm tools flatten the signed files. Recover their original
# paths from the admitted inventory and compare the entire uncompressed bytes.
jq -er '.android_bootstrap.first_stage_module_names[]' "$proof" | sort -u > early
sed -E 's/\.ko$//; s/-/_/g' modules.load | sort -u > late
comm -12 early late > overlap
[[ ! -s overlap ]]
printf 'u:object_r:vendor_file:s0\0' > expected-label
for name in "${modules[@]}"; do
    read -r expected path < <(awk -v name="$name.zst" '
        $2 ~ /^kernel\/([A-Za-z0-9_+-]+\/)*[A-Za-z0-9_+-]+\.ko\.zst$/ {
            base=$2; sub(/^.*\//,"",base)
            if (base == name) { print; ++count }
        }
        END { if (count != 1) exit 1 }
    ' "$inventory")
    file=rpm/$module_root/$path
    [[ -f $file && ! -L $file ]]
    printf '%s  %s\n' "$expected" "$file" | sha256sum --check --strict --status
    debugfs -R "dump /lib/modules/$name readback/$name" vendor_dlkm.img 2>> debugfs.log
    zstd -qdc -- "$file" | cmp -- - "readback/$name"
    debugfs -R "ea_get -f readback/$name.context /lib/modules/$name security.selinux" vendor_dlkm.img 2>> debugfs.log
    cmp -- expected-label "readback/$name.context"
    debugfs -R "stat /lib/modules/$name" vendor_dlkm.img 2>> debugfs.log > inode
    grep -Eq 'Type: regular +Mode: +0644 ' inode
    grep -Eq 'User: +0 +Group: +0 ' inode
done
for name in modules.load modules.dep modules.sha256; do
    debugfs -R "dump /lib/modules/$name readback/$name" vendor_dlkm.img 2>> debugfs.log
    cmp -- "$name" "readback/$name"
done
(cd readback; sha256sum -- *.ko) | cmp -- modules.sha256 -

image_sha=$(sha256sum < vendor_dlkm.img)
module_sha=$(sha256sum < modules.sha256)
load_sha=$(sha256sum < modules.load)
core_sha=$(sha256sum < "$core")
avbtool verify_image --image vendor_dlkm.img > avb-check.log 2>&1
avbtool info_image --image vendor_dlkm.img > avb-info
root=$(awk '$1=="Root" && $2=="Digest:" {print $3; ++count} END {if(count!=1) exit 1}' avb-info)
[[ $root =~ ^[a-f0-9]{64}$ ]]
jq -e --arg release "$release" --arg boot "$boot" --arg inventory "$inventory_sha" --arg cert "$certificate_sha" \
    --arg image "${image_sha%% *}" --arg tree "$root" --arg mods "${module_sha%% *}" --arg load "${load_sha%% *}" \
    --arg bundle "$bundle_sha" --arg core "${core_sha%% *}" --argjson count "${#modules[@]}" '
    select(.images["vendor_dlkm.img"] == {sha256:$image,verity_root_digest:$tree} and
           .late_modules == {schema_version:1,release_id:$release,boot_sha256:$boot,module_inventory_sha256:$inventory,
                             modules_sha256:$mods,modules_load_sha256:$load,module_count:$count}) |
    {images:{"vendor_dlkm.img":.images["vendor_dlkm.img"]},
     late_modules:(.late_modules + {module_certificate_sha256:$cert, core_rpm_sha256:$core,
                                    bundle_sha256:$bundle, activation:"staged"})}
' logical-overlay.json > result/logical-overlay.json
mv -- vendor_dlkm.img result/
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

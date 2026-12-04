#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Reconcile an AxionOS vendor_dlkm bundle with the already admitted core RPM.
set -Eeuo pipefail
export LC_ALL=C
umask 077

wireless=false
if [[ ${1:-} == --wireless ]]; then
    wireless=true
    shift
fi
[[ $# == 5 ]] || {
    printf 'Usage: %s [--wireless] VERIFIED_CORE BOOT_MODULES_RECEIPT LATE_BUNDLE BUNDLE_SHA256 NEW_OUTPUT\n' "${0##*/}" >&2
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
load_profile=$profile/native-graphics-modules.load
if "$wireless"; then load_profile=$profile/native-wireless-modules.load; fi
cmp -- "$load_profile" modules.load
mapfile -t modules < modules.load
[[ $(stat -c %s -- vendor_dlkm.img) == "$(jq -er .stock_vendor_dlkm.partition_bytes "$profile/logical-images.json")" ]]

module_root=usr/lib/modules/$release
artifact=usr/share/senemos/uke/$release
members=("./$artifact/unified/unified-boot-manifest.json" "./$artifact/unified/modules.sha256"
         "./$artifact/unified/senemos-uke-unified.boot.img"
         "./$artifact/module-signing.x509" "./$module_root/modules.dep" "./$module_root/modules.softdep")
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
preloaded_modules='[]'
if "$wireless"; then
    preloaded_modules=$(jq -ec --slurpfile core "$proof" '
        .late_modules.preloaded_modules |
        select(. == ["qcom_pdr_msg","qmi_helpers"] and
            (. - $core[0].android_bootstrap.first_stage_module_names | length == 0))
    ' logical-overlay.json)
fi
jq -r '.[]' <<< "$preloaded_modules" > preloaded
awk '
    function basename(path) { sub(/^.*\//,"",path); sub(/\.zst$/,"",path); return path }
    FILENAME == ARGV[1] { preloaded[$1] = 1; next }
    FILENAME == ARGV[2] { names[$1] = FNR; next }
    {
        sub(/:$/, "", $1)
        name = basename($1)
        if (!(name in names)) next
        if (seen[name]++) exit 1
        printf "%s:", name
        for (i=2; i<=NF; i++) {
            dep = basename($i)
            prior = dep; sub(/\.ko$/, "", prior); gsub(/-/, "_", prior)
            if (prior in preloaded) continue
            if (!(dep in names) || names[dep] >= names[name]) exit 1
            printf " %s", dep
        }
        print ""
    }
    END { if (length(names) != length(seen)) exit 1 }
' preloaded modules.load "rpm/$module_root/modules.dep" | cmp -- modules.dep -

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

wireless_firmware=null
if "$wireless"; then
    wireless_firmware=$(jq -ec --slurpfile lock "$profile/wireless-firmware-lock.json" '
        .wireless_firmware |
        select(.schema_version == 1 and (.inventory_sha256 | test("^[0-9a-f]{64}$")) and
            .packages == ($lock[0] | del(.schema_version) | map_values(del(.files)))) |
        select((.files | group_by(.package) | map({key:.[0].package,value:(map(.path) | sort)}) | from_entries) ==
            ($lock[0] | del(.schema_version) | map_values(.files | sort)))
    ' logical-overlay.json)
    jq -er '.files[] |
        select((.sha256 | test("^[0-9a-f]{64}$")) and (.bytes | floor == . and . > 0)) |
        [.path,.sha256,.bytes] | @tsv
    ' <<< "$wireless_firmware" > firmware-files
    [[ $(wc -l < firmware-files) == "$(jq -er '.files|length' <<< "$wireless_firmware")" ]]
    printf 'u:object_r:vendor_uke_native_firmware_file:s0\0' > expected-firmware-label
    while IFS=$'\t' read -r path expected bytes; do
        debugfs -R "dump /firmware/$path readback/firmware" vendor_dlkm.img 2>> debugfs.log
        [[ $(stat -c %s readback/firmware) == "$bytes" ]]
        printf '%s  readback/firmware\n' "$expected" | sha256sum --check --strict --quiet
        debugfs -R "ea_get -f readback/firmware.context /firmware/$path security.selinux" vendor_dlkm.img 2>> debugfs.log
        cmp -- expected-firmware-label readback/firmware.context
        rm -- readback/firmware readback/firmware.context
    done < firmware-files
    debugfs -R 'dump /lib/modules/modules.softdep readback/modules.softdep' vendor_dlkm.img 2>> debugfs.log
    for entry in 'softdep ath11k_ahb pre: qrtr_smd' 'softdep qcom_common pre: qcom_pd_mapper'; do
        grep -Fxq -- "$entry" "rpm/$module_root/modules.softdep"
        grep -Fxq -- "$entry" readback/modules.softdep
    done
fi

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
    --arg bundle "$bundle_sha" --arg core "${core_sha%% *}" --argjson count "${#modules[@]}" \
    --argjson preloaded_modules "$preloaded_modules" --argjson wireless_firmware "$wireless_firmware" '
    select(.images["vendor_dlkm.img"] == {sha256:$image,verity_root_digest:$tree} and
           .late_modules == ({schema_version:1,release_id:$release,boot_sha256:$boot,module_inventory_sha256:$inventory,
                              modules_sha256:$mods,modules_load_sha256:$load,module_count:$count} +
                             (if $preloaded_modules != [] then {$preloaded_modules} else {} end))) |
    {images:{"vendor_dlkm.img":.images["vendor_dlkm.img"]},
     late_modules:(.late_modules + {module_certificate_sha256:$cert, core_rpm_sha256:$core,
                                    bundle_sha256:$bundle, activation:"staged"})} |
    if $wireless_firmware != null then . + {$wireless_firmware} else . end
' logical-overlay.json > result/logical-overlay.json
mv -- vendor_dlkm.img result/
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

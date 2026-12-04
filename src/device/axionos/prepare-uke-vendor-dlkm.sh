#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Assemble a late-module image for the pinned AxionOS vendor_dlkm role.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077

wireless=
wireless_pin=
if [[ ${1:-} == --wireless-firmware ]]; then
    (( $# == 9 ))
    wireless=$(realpath -e -- "$2")
    wireless_pin=$3
    [[ -d $wireless && $wireless_pin =~ ^[0-9a-f]{64}$ ]]
    shift 3
fi
[[ $# == 6 ]] || {
    printf 'Usage: %s [--wireless-firmware STAGE SHA256] STOCK_VENDOR_DLKM VERIFIED_BOOT_PROOF VERIFIED_MODULE_STAGE STAGE_INVENTORY_SHA256 VERITYSETUP NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
die() { printf 'vendor_dlkm: %s\n' "$1" >&2; exit 1; }
stock=$(realpath -e -- "$1")
proof=$(realpath -e -- "$2")
stage=$(realpath -e -- "$3")
lock_sha=$4
verity=$(realpath -e -- "$5")
[[ -f $stock && -x $verity && $lock_sha =~ ^[0-9a-f]{64}$ && ! -e $6 && ! -L $6 ]]
output=$(realpath -m -- "$6")
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123/logical-images.json
manifest=$proof/unified-boot-manifest.json

ota=$(jq -er '.ota_sha256 | select(test("^[a-f0-9]{64}$"))' "$profile")
epoch=$(jq -er '.filesystem_epoch' "$profile")
[[ $epoch =~ ^[0-9]{1,10}$ ]]
read -r stock_sha partition_bytes filesystem_bytes modules_entries < <(jq -er '
    .stock_vendor_dlkm |
    select((.sha256 | test("^[a-f0-9]{64}$")) and .partition_bytes > .filesystem_bytes and .modules_entries > 0) |
    [.sha256,.partition_bytes,.filesystem_bytes,.modules_entries] | @tsv
' "$profile")
printf '%s  %s\n' "$stock_sha" "$stock" "$lock_sha" "$stage/ramdisk.sha256" |
    sha256sum --check --strict --status
read -r release boot inventory < <(jq -er --arg ota "$ota" '
    select(.schema_version == 1 and .architecture == "aarch64" and .proof_only == true and
           .android_bootstrap.ota_sha256 == $ota and .android_bootstrap.release_id == .release_id) |
    [.release_id, .boot.boot_sha256, .module_inventory_sha256] | @tsv
' "$manifest")
[[ $release =~ ^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-unstable$ &&
   $boot =~ ^[a-f0-9]{64}$ && $inventory =~ ^[a-f0-9]{64}$ ]]
printf '%s  %s\n' "$boot" "$proof/senemos-uke-unified.boot.img" "$inventory" "$proof/modules.sha256" |
    sha256sum --check --strict --status
read -r block available < <(stat -f -c '%S %a' "${output%/*}")
((block * available >= 512 * 1024 * 1024))
work=$(mktemp -d -- "${output%/*}/.vendor-dlkm.XXXXXXXX")
trap 'status=$?; if ((status)) && [[ -f $work/debugfs.log ]]; then tail -n 10 "$work/debugfs.log" >&2; fi; find "$work" -depth -delete' EXIT
cd -- "$work"
mkdir result flat readback staged
[[ -d $stage/ramdisk/lib && ! -L $stage/ramdisk/lib ]]
cp -- "$stage/ramdisk.sha256" stage.sha256
printf '%s  stage.sha256\n' "$lock_sha" | sha256sum --check --strict --status
cp -a --reflink=auto --no-preserve=ownership -- "$stage/ramdisk/lib" staged/
(cd staged; find lib -type f -print0 | sort -z | xargs -0 sha256sum) | cmp -- stage.sha256 -
mods=$work/staged/lib/modules/$release
[[ -d $mods && $(realpath -e -- "$mods") == "$mods" ]]
[[ -f $mods/modules.load && ! -L $mods/modules.load && -f $mods/modules.dep && ! -L $mods/modules.dep ]]
preloaded='[]'
if [[ -e $mods/modules.preloaded || -L $mods/modules.preloaded ]]; then
    [[ -f $mods/modules.preloaded && ! -L $mods/modules.preloaded ]]
    preloaded=$(jq -ec --rawfile names "$mods/modules.preloaded" '
        .android_bootstrap.first_stage_module_names as $early |
        ($names | rtrimstr("\n") | if length > 0 then split("\n") else [] end) |
        select(. == unique and all(.[]; test("^[A-Za-z0-9_]+$")) and (. - $early | length == 0))
    ' "$manifest")
fi

[[ $(stat -c '%s' "$stock") == "$partition_bytes" ]]
avbtool verify_image --image "$stock" > stock-avb.log 2>&1
avbtool info_image --image "$stock" > stock-avb.info
grep -Eq "^Original image size: +$filesystem_bytes bytes$" stock-avb.info
cp --reflink=auto --sparse=always -- "$stock" result/vendor_dlkm.img
image=$work/result/vendor_dlkm.img
chmod 0600 "$image"
printf '%s  %s\n' "$stock_sha" "$image" | sha256sum --check --strict --status

awk '
    NF != 1 || $1 !~ /^kernel\/([A-Za-z0-9_+-]+\/)*[A-Za-z0-9_+-]+\.ko$/ || length($1) > 240 { exit 1 }
    { base=$1; sub(/^.*\//,"",base); name=base; gsub(/-/,"_",name); if (seen[name]++) exit 1; print }
    END { if (length(seen) < 1 || length(seen) > 64) exit 1 }
' "$mods/modules.load" > paths
mapfile -t modules < paths
for path in "${modules[@]}"; do
    name=${path##*/}
    [[ -f $mods/$path && $(realpath -e -- "$mods/$path") == "$mods/$path" ]]
    signature=$(modinfo -F sig_key "$mods/$path")
    vermagic=$(modinfo -F vermagic "$mods/$path")
    [[ -n $signature && ${vermagic%% *} == "$release" ]]
    cp -- "$mods/$path" "flat/$name"
    printf '%s\n' "$name"
done > flat/modules.load
awk '
    NR==FNR { names[$1]=FNR; next }
    NF<1 { exit 1 }
    {
        source=$1; if (!sub(/:$/, "", source) || !(source in names) || sources[source]++) exit 1
        for (i=2;i<=NF;i++) if (!($i in names) || names[$i]>=names[source]) exit 1
        for (i=1;i<=NF;i++) { sub(/^.*\//,"",$i); printf "%s%s", (i>1?" ":""), $i }
        print ""
    }
    END { if (length(sources)!=length(names)) exit 1 }
' paths "$mods/modules.dep" > flat/modules.dep
for file in alias blocklist options softdep; do
    [[ -f $mods/modules.$file && ! -L $mods/modules.$file ]]
    cp -- "$mods/modules.$file" "flat/modules.$file"
done
(cd flat; for name in *.ko; do sha256sum -- "$name"; done) > flat/modules.sha256

wireless_receipt=null
if [[ -n $wireless ]]; then
    for name in ath11k_ahb.ko qcom_q6v5_pas.ko cfg80211.ko qrtr-smd.ko; do
        [[ -f flat/$name ]] || die "wireless firmware requires $name"
    done
    for name in SHA256SUMS wireless-firmware.json; do
        [[ -f $wireless/$name && ! -L $wireless/$name ]]
        cp -- "$wireless/$name" "$name"
    done
    printf '%s  SHA256SUMS\n' "$wireless_pin" | sha256sum --check --strict --quiet
    awk '$2 == "wireless-firmware.json" && NF == 2 {print; ++n} END {if (n != 1) exit 1}' SHA256SUMS |
        sha256sum --check --strict --quiet
    firmware_lock=$here/uke-2.9-20261123/wireless-firmware-lock.json
    wireless_receipt=$(jq -ec --arg pin "$wireless_pin" --slurpfile lock "$firmware_lock" '
        select(.schema_version == 1 and .packages == ($lock[0] | del(.schema_version) | map_values(del(.files)))) |
        select((.files | map({key:.package,value:.path}) | group_by(.key) |
            map({key:.[0].key,value:(map(.value) | sort)}) | from_entries) ==
            ($lock[0] | del(.schema_version) | map_values(.files | sort))) |
        select(all(.files[]; (.sha256 | test("^[0-9a-f]{64}$")) and (.bytes | floor == . and . > 0))) |
        . + {inventory_sha256:$pin}
    ' wireless-firmware.json)
    jq -er '.files[] | [.path,.bytes,.sha256] | @tsv' <<< "$wireless_receipt" > wireless.tsv
    while IFS=$'\t' read -r path size digest; do
        source=$wireless/firmware/$path
        [[ -f $source && $(realpath -e -- "$source") == "$source" ]]
        install -D -m 0644 -- "$source" "firmware/$path"
        [[ $(stat -c %s -- "firmware/$path") == "$size" ]]
        printf '%s  firmware/%s\n' "$digest" "$path" | sha256sum --check --strict --quiet
    done < wireless.tsv
fi

# Keep the stock filesystem UUID, directory inodes and non-module files.
# The stock flat directory contains only regular files, each owned by root.
debugfs -R 'ls -p /lib/modules' "$stock" 2> debugfs.log |
    awk -F/ -v entries="$modules_entries" '
        NF == 0 || $6=="." || $6==".." {next}
        NF != 8 || $3 != 100644 || $4 != 0 || $5 != 0 ||
            $6 !~ /^([A-Za-z0-9_+.-]+\.ko|modules\.(alias|blocklist|dep|load|softdep))$/ ||
            $7 !~ /^[0-9]+$/ || seen[$6]++ { exit 1 }
        { print $6 }
        END { if (length(seen) != entries) exit 1 }
    ' > stock-list
printf 'u:object_r:vendor_file:s0\0' > expected-label
debugfs -R 'ea_get -f stock-label /lib/modules/modules.load security.selinux' "$stock" 2>> debugfs.log
cmp -- stock-label expected-label
debugfs -R 'ea_get -f stock-directory-label /lib/modules security.selinux' "$stock" 2>> debugfs.log
cmp -- stock-directory-label expected-label
printf 'set_current_time @%s\n' "$epoch" > edit
while IFS= read -r name; do printf 'rm /lib/modules/%s\n' "$name"; done < stock-list >> edit
for source in flat/*; do
    name=${source##*/}
    printf 'write %s /lib/modules/%s\n' "$source" "$name"
    printf 'ea_set -f expected-label /lib/modules/%s security.selinux\n' "$name"
    printf 'set_inode_field /lib/modules/%s uid 0\nset_inode_field /lib/modules/%s gid 0\nset_inode_field /lib/modules/%s mode 0100644\n' "$name" "$name" "$name"
done >> edit
if [[ -n $wireless ]]; then
    debugfs -R 'ls -p /' "$stock" 2>> debugfs.log |
        awk -F/ '$6 == "firmware" {found=1} END {exit found}'
    printf 'u:object_r:vendor_uke_native_firmware_file:s0\0' > firmware-label
    printf 'u:object_r:vendor_firmware_file:s0\0' > firmware-directory-label
    while IFS= read -r directory; do
        printf 'mkdir /%s\nea_set -f firmware-directory-label /%s security.selinux\n' "$directory" "$directory"
    done < <(find firmware -type d -print | sort) >> edit
    while IFS=$'\t' read -r path _; do
        printf 'write firmware/%s /firmware/%s\nea_set -f firmware-label /firmware/%s security.selinux\n' "$path" "$path" "$path"
    done < wireless.tsv >> edit
fi
debugfs -w -f edit "$image" >> debugfs.log 2>&1
debugfs -R 'ls -p /lib/modules' "$image" 2>> debugfs.log |
    awk -F/ '
        NF == 0 || $6=="." || $6==".." {next}
        $2=="0" && $3=="000000" && $4=="0" && $5=="0" && $7=="0" {next}
        NF != 8 || $3 != 100644 || $4 != 0 || $5 != 0 || seen[$6]++ { print "unexpected inode record: " $0 > "/dev/stderr"; exit 1 }
        { print $6 }
    ' | sort > written-list
printf '%s\n' flat/* | sed 's|^flat/||' | sort | cmp -- written-list -
for source in flat/*; do
    name=${source##*/}
    debugfs -R "dump /lib/modules/$name readback/$name" "$image" 2>> debugfs.log
    cmp -- "$source" "readback/$name"
    debugfs -R "ea_get -f readback/$name.label /lib/modules/$name security.selinux" "$image" 2>> debugfs.log
    cmp -- expected-label "readback/$name.label"
done
if [[ -n $wireless ]]; then
    while IFS= read -r directory; do
        debugfs -R "ea_get -f readback/firmware-context /$directory security.selinux" "$image" 2>> debugfs.log
        cmp -- firmware-directory-label readback/firmware-context
        rm -- readback/firmware-context
    done < <(find firmware -type d -print)
    while IFS=$'\t' read -r path _; do
        debugfs -R "dump /firmware/$path readback/firmware-file" "$image" 2>> debugfs.log
        cmp -- "firmware/$path" readback/firmware-file
        debugfs -R "ea_get -f readback/firmware-context /firmware/$path security.selinux" "$image" 2>> debugfs.log
        cmp -- firmware-label readback/firmware-context
        debugfs -R "stat /firmware/$path" "$image" 2>> debugfs.log > readback/firmware-inode
        grep -Eq 'Type: regular +Mode: +0644 ' readback/firmware-inode
        grep -Eq 'User: +0 +Group: +0 ' readback/firmware-inode
        rm -- readback/firmware-file readback/firmware-context
    done < wireless.tsv
fi
for dir in / /lib /lib/modules /etc; do
    if [[ $dir != /lib/modules ]]; then
        debugfs -R "ls -p $dir" "$stock" 2>> debugfs.log |
            cmp -- - <(debugfs -R "ls -p $dir" "$image" 2>> debugfs.log |
                awk -F/ -v added="$([[ $dir == / && -n $wireless ]] && printf firmware || :)" '$6 != added || added == ""')
    fi
    debugfs -R "ea_list $dir" "$stock" 2>> debugfs.log |
        cmp -- - <(debugfs -R "ea_list $dir" "$image" 2>> debugfs.log)
done
for path in NOTICE.xml.gz build.prop fs_config_dirs fs_config_files; do
    debugfs -R "dump /etc/$path original" "$stock" 2>> debugfs.log
    debugfs -R "dump /etc/$path copied" "$image" 2>> debugfs.log
    cmp -- original copied
    unlink original
    unlink copied
    debugfs -R "stat /etc/$path" "$stock" 2>> debugfs.log |
        cmp -- - <(debugfs -R "stat /etc/$path" "$image" 2>> debugfs.log)
done
e2fsck -fn "$image" > result/e2fsck.log 2>&1
[[ $(blkid -p -s UUID -o value "$stock") == "$(blkid -p -s UUID -o value "$image")" ]]

source "$here/refresh-uke-axion-verity.sh"
refresh_verity "$image" vendor_dlkm > result/avb.log 2>&1
avbtool info_image --image "$image" > result/avb.info
ignore_root='s/(Root Digest:[[:space:]]+)[a-f0-9]{64}$/\1/'
sed -E "$ignore_root" stock-avb.info | cmp -- - <(sed -E "$ignore_root" result/avb.info)
printf '%s  %s\n' "$stock_sha" "$stock" | sha256sum --check --strict --quiet

new_sha=$(sha256sum < "$image")
module_manifest=$(sha256sum < readback/modules.sha256)
module_load=$(sha256sum < readback/modules.load)
jq -n --arg sha256 "${new_sha%% *}" --arg verity_root_digest "$(<vendor_dlkm.digest)" --arg release_id "$release" \
    --arg boot_sha256 "$boot" --arg module_inventory_sha256 "$inventory" --arg modules_sha256 "${module_manifest%% *}" \
    --arg modules_load_sha256 "${module_load%% *}" --argjson module_count "${#modules[@]}" --argjson preloaded_modules "$preloaded" \
    --argjson wireless_firmware "$wireless_receipt" '
    {images:{"vendor_dlkm.img":{$sha256,$verity_root_digest}},
     late_modules:{schema_version:1,$release_id,$boot_sha256,$module_inventory_sha256,$modules_sha256,$modules_load_sha256,$module_count}} |
    (if $preloaded_modules != [] then .late_modules += {$preloaded_modules} else . end) |
    if $wireless_firmware != null then . + {$wireless_firmware} else . end
' > result/logical-overlay.json
cp -- readback/modules.{sha256,load,dep} result/
(cd result; sha256sum vendor_dlkm.img logical-overlay.json modules.sha256 modules.load modules.dep > SHA256SUMS)
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

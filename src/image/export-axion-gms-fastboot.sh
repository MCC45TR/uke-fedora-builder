#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Export the PC installer's Android boot inputs from an already signed GMS set.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }
digest() { sha256sum < "$1" | cut -d ' ' -f 1; }
identity() { stat -Lc '%d:%i:%s:%y:%z' -- "$1"; }
sha='^[0-9a-f]{64}$'
[[ $# == 9 && $2 =~ $sha && $5 =~ $sha && $8 =~ $sha && ! -e $9 && ! -L $9 ]] ||
    fail 'Usage: export-axion-gms-fastboot.sh PAIR_DIR PAIR_SHA256 SIGNED_IMAGES ROOT_PUBLIC_PEM ROOT_AVBPUBKEY_SHA256 CHILD_PUBLIC_PEM DLKM_JSON DLKM_SHA256 NEW_OUTPUT'
pair=$(realpath -e -- "$1")
images=$(realpath -e -- "$3")
root_key=$4
child_key=$6
output=$(realpath -m -- "$9")
here=$(cd -- "$(dirname -- "$0")" && pwd)
late=$here/../device/axionos/uke-2.9-20261208-gms/late-modules.json
tool=${AVBTOOL:-avbtool}
command -v "$tool" >/dev/null || fail 'Install the host avbtool.'
work=$(mktemp -d -- "$output.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir "$work/images" "$work/result"

copy_record() {
    [[ -f $1 && ! -L $1 && $(stat -c %s -- "$1") -le 65536 ]] || fail 'Invalid signing input record.'
    head -c 65537 -- "$1" > "$2"
    (( $(stat -c %s -- "$2") <= 65536 )) || fail 'Signing input record changed size.'
}
copy_record "$pair/pair.json" "$work/pair.json"
copy_record "$pair/proof/unified-boot-manifest.json" "$work/kernel.json"
copy_record "$pair/logical/logical-images.json" "$work/logical.json"
copy_record "$root_key" "$work/root.pem"
copy_record "$child_key" "$work/child.pem"
copy_record "$7" "$work/dlkm.json"
[[ $(digest "$work/dlkm.json") == "$8" ]] || fail "Unexpected module receipt digest."
[[ $(digest "$work/pair.json") == "$2" ]] || fail 'The paired Android and Fedora record differs from its independent digest.'
jq -se --arg kernel "$(digest "$work/kernel.json")" --arg logical "$(digest "$work/logical.json")" \
    --slurpfile manifest "$work/kernel.json" --slurpfile logical_images "$work/logical.json" '
    def sha: type=="string" and test("^[0-9a-f]{64}$") and (test("^0+$")|not);
    select(length==1 and ($manifest|length)==1 and ($logical_images|length)==1) | .[0] as $pair |
    $manifest[0] as $m | $logical_images[0] as $l | $m.android_bootstrap as $a |
    $pair.scope=="system-vendor-odm-only" and $pair.root_avb_signed==false and
    $pair.unified_manifest_sha256==$kernel and $pair.logical_images_sha256==$logical and
    $pair.pins.schema_version==1 and $pair.pins.profile_id=="axionos-2.9-20261208-gms-uke" and
    $pair.pins.fastboot_sha256=="2a521ffc838593889fc4eaa46e4e8a13a17d99402d60461dd308b06006cc116a" and
    ($m.release_id|type=="string" and test("^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-unstable$")) and
    $m.schema_version==1 and $m.architecture=="aarch64" and $m.boot_profile=="systemd-shared-v1" and
    $m.release_id==$pair.pins.release_id and $m.release_id==$pair.image.release and
    $pair.image.evidence=="offline-image-comparison" and
    $m.boot.kernel_sha256==$pair.image.common_image_sha256 and
    $m.boot.boot_sha256==$pair.image.android_boot_sha256 and
    $a.evidence_class=="prelink" and $a.profile_id==$pair.pins.profile_id and
    $a.fastboot_sha256==$pair.pins.fastboot_sha256 and $a.vbmeta_system_sha256==$pair.pins.vbmeta_system_sha256 and
    $a.reference_vbmeta_system_sha256!=$a.vbmeta_system_sha256 and
    all($a.payload_sha256,$a.vbmeta_system_sha256,$pair.pins.avbpubkey_sha256,$m.boot.boot_sha256; sha) and
    ($l.images|keys)==["odm.img","system.img","vendor.img"] and all($l.images[]; .sha256|sha)
' "$work/pair.json" >/dev/null || fail 'The signed set does not describe the paired December GMS kernel inputs.'

for key in root child; do
    openssl pkey -pubin -in "$work/$key.pem" -noout
    "$tool" extract_public_key --key "$work/$key.pem" --output "$work/$key.avbpubkey"
done
[[ $(digest "$work/root.avbpubkey") == "$5" &&
   $(digest "$work/child.avbpubkey") == "$(jq -er .pins.avbpubkey_sha256 "$work/pair.json")" ]] ||
    fail 'The root or system child public key differs from its independent digest.'

required=(boot dtbo init_boot odm product recovery system system_dlkm system_ext vbmeta vbmeta_system vendor vendor_boot vendor_dlkm)
for name in "${required[@]}"; do
    file=$images/$name.img
    [[ -f $file && ! -L $file ]] || fail "Missing regular Android image $name.img."
    bytes=$(stat -c %s -- "$file")
    (( bytes > 0 && bytes <= 34359738368 )) || fail "Invalid Android image size for $name.img."
    printf '%s\t%s\n' "$name" "$(identity "$file")" >> "$work/before.tsv"
    ln -s -- "$file" "$work/images/$name.img"
    jq -nc --arg file "$name.img" --arg hash "$(digest "$file")" --argjson bytes "$bytes" \
        '{key:$file,value:{sha256:$hash,$bytes}}' >> "$work/images.jsonl"
done
jq -s 'from_entries' "$work/images.jsonl" > "$work/inventory.json"
jq -e --slurpfile kernel "$work/kernel.json" --slurpfile logical "$work/logical.json" '
    .["boot.img"]=={sha256:$kernel[0].boot.boot_sha256,bytes:100663296} and
    .["vbmeta_system.img"]=={sha256:$kernel[0].android_bootstrap.vbmeta_system_sha256,bytes:4096} and
    .["vbmeta.img"].bytes==8192 and
    ([.["odm.img"].sha256,.["system.img"].sha256,.["vendor.img"].sha256]==
        [$logical[0].images["odm.img"].sha256,$logical[0].images["system.img"].sha256,$logical[0].images["vendor.img"].sha256])
' "$work/inventory.json" >/dev/null || fail 'The boot or logical images differ from the signed kernel pairing.'

descriptor_roles() {
    "$tool" info_image --image "$work/images/$1.img" |
        awk -v rollback="$2" -v chains="$3" '
            /^Rollback Index:/ { if ($3 != rollback) exit 1; indices++ }
            /^Rollback Index Location:/ { if ($4 != 0) exit 1; locations++ }
            /^Flags:/ { if ($2 != 0) exit 1; flags++ }
            /^ +Flags:/ { if ($2 != 0) exit 1 }
            /^[[:space:]]+Chain Partition descriptor:/ { chain_count++; pending_chain=1 }
            pending_chain && /^ +Partition Name: +[a-z_]+$/ {
                if ($3!="vbmeta_system") exit 1
                pending_chain=0
            }
            /^ +Partition Name: +[a-z_]+$/ { print $3 }
            END { if (indices != 1 || locations != 1 || flags != 1 || chain_count+0 != chains || pending_chain) exit 1 }' | sort
}
descriptor_roles vbmeta 0 1 | cmp -s - <(printf '%s\n' boot dtbo init_boot odm recovery system_dlkm vbmeta_system vendor vendor_boot vendor_dlkm) ||
    fail 'Unexpected partitions or rollback policy in the root AVB metadata.'
descriptor_roles vbmeta_system 1 0 | cmp -s - <(printf '%s\n' product system system_ext) ||
    fail 'Unexpected partitions or rollback policy in the system child metadata.'
# avbtool applies the top-level --key to every image when following chains.
# Verify the descriptor and then the child explicitly with its configured key.
"$tool" verify_image --image "$work/images/vbmeta.img" --key "$work/root.pem" \
    --expected_chain_partition "vbmeta_system:1:$work/child.avbpubkey" >&2
"$tool" verify_image --image "$work/images/vbmeta_system.img" --key "$work/child.pem" >&2
"$tool" info_image --image "$work/images/vbmeta.img" |
    awk '/^    [^ ]/ {part=""}
        /^ +Partition Name:/ {part=$3}
        /^ +Root Digest:/ && (part=="system_dlkm" || part=="vendor_dlkm") {
            if (seen[part]++ || length($3)!=64 || $3!~/^[0-9a-f]+$/) exit 1
            print part, $3
        }
        END {if (length(seen)!=2) exit 1}' |
    jq -Rs 'split("\n")|map(select(length>0)|split(" ")|{key:.[0],value:.[1]})|from_entries' > "$work/roots.json"
jq -se --slurpfile kernel "$work/kernel.json" --slurpfile pair "$work/pair.json" \
    --slurpfile late "$late" --slurpfile images "$work/inventory.json" --slurpfile roots "$work/roots.json" \
    --arg profile_sha "$(digest "$late")" -f "$here/verify-axion-gms-dlkm.jq" "$work/dlkm.json" > /dev/null ||
    fail 'The two signed DLKM images must match the reviewed module stage and this kernel.'
vbmeta_digest=$("$tool" calculate_vbmeta_digest --hash_algorithm sha256 --image "$work/images/vbmeta.img")
[[ $vbmeta_digest =~ $sha ]]

for name in boot vbmeta vbmeta_system; do
    cp --reflink=auto -- "$work/images/$name.img" "$work/result/$name.img"
    [[ $(digest "$work/result/$name.img") == "$(jq -er --arg file "$name.img" '.[$file].sha256' "$work/inventory.json")" ]]
done
for name in "${required[@]}"; do
    printf '%s\t%s\n' "$name" "$(identity "$work/images/$name.img")"
done | cmp -s - "$work/before.tsv" || fail 'An Android input changed during verified export.'

jq -n --arg pair_sha256 "$2" --arg dlkm_sha256 "$8" --arg root_avbpubkey_sha256 "$5" --arg vbmeta_digest "$vbmeta_digest" \
    --slurpfile inventory "$work/inventory.json" \
    '{schema_version:1,$pair_sha256,$dlkm_sha256,$root_avbpubkey_sha256,$vbmeta_digest,images:$inventory[0]}' > "$work/result/avb-verification.json"
jq -n --arg dlkm_sha256 "$8" --arg receipt_sha256 "$(digest "$work/result/avb-verification.json")" --arg vbmeta_digest "$vbmeta_digest" \
    --slurpfile manifest "$work/kernel.json" --slurpfile inventory "$work/inventory.json" '
    $manifest[0] as $m | {schema_version:1,evidence_class:"source-built",$receipt_sha256,$vbmeta_digest,
        release_id:$m.release_id,boot_profile:$m.boot_profile,android_payload_sha256:$m.android_bootstrap.payload_sha256,
        profile_id:$m.android_bootstrap.profile_id,fastboot_sha256:$m.android_bootstrap.fastboot_sha256,
        module_inventory_sha256:$m.module_inventory_sha256,module_certificate_sha256:$m.module_certificate_sha256,
        common_image_sha256:$m.boot.kernel_sha256,$dlkm_sha256,
        images:($inventory[0]|map_values(.sha256)),image_bytes:($inventory[0]|map_values(.bytes))}
' > "$work/result/axion-cohort.json"
jq -se --slurpfile kernel "$work/kernel.json" --slurpfile stock "${late%/*}/stock-companions.json" \
    --arg image "$(jq -er .image.common_image_sha256 "$work/pair.json")" \
    -f "$here/verify-axion-gms-companions.jq" "$work/result/axion-cohort.json" >/dev/null ||
    fail 'December boot inputs or signed module identities differ from the shared build.'
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -e $work/result ]] || fail 'The Android artifact destination already exists.'
sha256sum -- "$output/axion-cohort.json"

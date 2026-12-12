#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# PC-only fixture for the shared-installer entries and their release binding.
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
mkdir "$work/input" "$work/checked" "$work/refused"
input=$work/input
release=7.3.8-31-unstable
digest() { sha256sum < "$1" | cut -d ' ' -f 1; }

# The native Senemos writer produced these v1 image digests for the fixed inputs.
ids=(71f82cbb-dd24-4e7a-baa2-8258f75bd466 e90e8c58-ec2f-45c3-b0c0-da0399867e2d
     e0e0cf62-0717-4a62-8acf-ac4612364dee 1bf71a40-2261-41cf-9ee2-35def740119a)
epoch=c3ad23ad-15ba-4ad5-a967-aca9aa328fc5
state_writer=$repo/src/image/make-boot-state-image.sh
bash "$state_writer" "${ids[@]}" - "$epoch" > "$work/default.state"
bash "$state_writer" "${ids[@]}" a300fdfe-9f00-43f6-881e-3cf8261a50f6 "$epoch" > "$work/rescue.state"
[[ $(digest "$work/default.state") == 55248861fbb0b1562487f107a4bce8f3e3b12c8c1356bdf26bb9bceff9c4cf87 &&
   $(digest "$work/rescue.state") == 34bf8d40a6f5f3c521a44a31e8cbcf265fdb3c8e670d72f40dc9342fb9f82850 ]]
if bash "$state_writer" "${ids[@]}" "${ids[3]}" "$epoch" >/dev/null 2>&1; then exit 1; fi

truncate -s 4096 "$work/vmlinuz"
printf 'fixture kernel' | dd of="$work/vmlinuz" conv=notrunc status=none
printf 'ARM\144' | dd of="$work/vmlinuz" bs=1 seek=56 conv=notrunc status=none
truncate -s 100663296 "$input/boot.img"
printf 'ANDROID!\x00\x10\x00\x00\x00\x00\x00\x00\xa8\x01\x00\x22\x30\x06\x00\x00' |
    dd of="$input/boot.img" conv=notrunc status=none
printf '\x04' | dd of="$input/boot.img" bs=1 seek=40 conv=notrunc status=none
dd if="$work/vmlinuz" of="$input/boot.img" bs=4096 seek=1 conv=notrunc status=none
for image in vbmeta.img vbmeta_system.img; do
    truncate -s 4096 "$input/$image"
    printf 'AVB0' | dd of="$input/$image" conv=notrunc status=none
done
printf 'Untrusted extra artifact\n' > "$input/fastboot-info.txt"
other=$(digest "$work/vmlinuz")
jq -n --arg release "$release" --arg boot "$(digest "$input/boot.img")" \
    --arg vbmeta "$(digest "$input/vbmeta.img")" --arg child "$(digest "$input/vbmeta_system.img")" \
    --arg other "$other" '
    {schema_version:1,evidence_class:"source-built",release_id:$release,boot_profile:"systemd-shared-v1",
     receipt_sha256:$other,vbmeta_digest:$other,android_payload_sha256:$other,
     images:{"boot.img":$boot,"vbmeta.img":$vbmeta,"vbmeta_system.img":$child,
             "init_boot.img":$other,"vendor_boot.img":$other,"dtbo.img":$other,"recovery.img":$other,
             "system.img":$other,"vendor.img":$other,"odm.img":$other,"system_ext.img":$other,"product.img":$other,
             "system_dlkm.img":$other,"vendor_dlkm.img":$other}} |
    .image_bytes = (.images | map_values(4096) | .["boot.img"]=100663296)
' > "$input/axion-cohort.json"
cp "$input/axion-cohort.json" "$work/original.json"
jq '{schema_version, release_id, boot_profile, android_bootstrap:{evidence_class:"prelink",
    payload_sha256:.android_payload_sha256, vbmeta_system_sha256:.images["vbmeta_system.img"]}}' \
    "$work/original.json" > "$work/signed-kernel.json"
cp "$work/signed-kernel.json" "$work/signed-kernel.original.json"
stage() { bash "$repo/src/image/stage-shared-fastboot.sh" "$input" "$1" "$release" "$2" "$work/signed-kernel.json" "$3"; }
pin=$(digest "$input/axion-cohort.json")
stage "$pin" "$work/vmlinuz" "$work/checked"
diff -u <(printf '%s\n' shared-android-cohort.json shared-boot.img shared-vbmeta.img shared-vbmeta_system.img) \
    <(ls -1 "$work/checked")
cmp "$input/boot.img" "$work/checked/shared-boot.img"
cmp "$input/axion-cohort.json" "$work/checked/shared-android-cohort.json"

reject() {
    if stage "$1" "$2" "$work/refused"; then
        echo 'Unexpected shared Android asset admission.' >&2
        exit 1
    fi
    [[ -z $(find "$work/refused" -mindepth 1 -print -quit) ]]
}
reject "$other" "$work/vmlinuz"
# The December profile binds fixed stock inputs and the module build to the
# same raw Image. Keep the legacy fixture above as an independent control.
stock=$repo/src/device/axionos/uke-2.9-20261208-gms/stock-companions.json
jq --slurpfile stock "$stock" --arg other "$other" '
    $stock[0] as $s |
    . + {profile_id:$s.profile_id,fastboot_sha256:$s.fastboot_sha256,dlkm_sha256:$other,
        module_inventory_sha256:$other,module_certificate_sha256:$other,common_image_sha256:$other} |
    .images+=($s.images|map_values(.sha256)) | .image_bytes+=($s.images|map_values(.bytes))
' "$work/original.json" > "$work/gms.json"
jq --slurpfile c "$work/gms.json" '
    $c[0] as $g | .boot={boot_sha256:$g.images["boot.img"],kernel_sha256:$g.common_image_sha256} |
    .+=($g|{module_inventory_sha256,module_certificate_sha256}) |
    .android_bootstrap+=($g|{profile_id,fastboot_sha256,module_inventory_sha256,module_certificate_sha256})
' "$work/signed-kernel.original.json" > "$work/gms-kernel.json"
cp "$work/gms.json" "$input/axion-cohort.json"
reject "$(digest "$input/axion-cohort.json")" "$work/vmlinuz"
cp "$work/gms-kernel.json" "$work/signed-kernel.json"
mkdir "$work/gms"
stage "$(digest "$input/axion-cohort.json")" "$work/vmlinuz" "$work/gms"
(
    cd "$work/gms"
    check="$repo/src/image/verify-shared-fastboot-zip.sh"
    pin=$(digest shared-android-cohort.json)
    printf 'desktop root' > userdata.img
    root=$(digest userdata.img)
    size=$(stat -c %s userdata.img)
    ln -s shared-boot.img boot.img
    bundle() {
        jq -n --arg pin "$pin" --arg sha "$(digest boot.img)" --arg shared "$(digest shared-boot.img)" \
            --arg root "$root" --argjson size "$size" '
            {shared_install_assets:{receipt:"shared-android-cohort.json",receipt_sha256:$pin,
               boot:"shared-boot.img",fedora_root:"userdata.img"},boot_sha256:$sha,
             images:{"userdata.img":{sha256:$root,stored_bytes:$size},
               "boot.img":{sha256:$sha,stored_bytes:100663296},
               "shared-boot.img":{sha256:$shared,stored_bytes:100663296}}}
        ' > manifest.json
        zip -q -1 "$1" boot.img shared-boot.img manifest.json userdata.img shared-android-cohort.json
    }
    verify() {
        bash "$check" "$1" "$work/vmlinuz" "$work/gms-kernel.json" "$pin" "$root" "$size"
    }
    bundle valid.zip
    verify valid.zip
    printf 'Desktop root' > userdata.img
    zip -q -1 valid.zip userdata.img
    if verify valid.zip > refused-root; then exit 1; fi
    printf 'desktop root' > userdata.img
    unlink boot.img
    cp --reflink=auto shared-boot.img boot.img
    printf 'X' | dd of=boot.img bs=1 seek=4096 conv=notrunc status=none
    bundle other-kernel.zip
    if verify other-kernel.zip > refused-kernel; then exit 1; fi
    grep -Fq 'differ' refused-kernel
)
for f in dtbo init_boot vendor_boot product system_ext; do
    jq --arg f "$f.img" --arg other "$other" '.images[$f]=$other' "$work/gms.json" > "$input/axion-cohort.json"
    reject "$(digest "$input/axion-cohort.json")" "$work/vmlinuz"
done
for filter in 'del(.profile_id)' 'del(.dlkm_sha256)' '.ota_sha256="legacy"' \
    '.module_certificate_sha256=("f"*64)' '.module_inventory_sha256=("e"*64)' \
    '.common_image_sha256=("c"*64)' '.image_bytes["init_boot.img"]+=1'; do
    jq "$filter" "$work/gms.json" > "$input/axion-cohort.json"
    reject "$(digest "$input/axion-cohort.json")" "$work/vmlinuz"
done
cp "$work/original.json" "$input/axion-cohort.json"
reject "$pin" "$work/vmlinuz"
cp "$work/signed-kernel.original.json" "$work/signed-kernel.json"
echo 'December profile, companion hashes, signed module inventory and Image identity checks passed.'
cp "$work/vmlinuz" "$work/other-kernel"
printf 'x' | dd of="$work/other-kernel" conv=notrunc status=none
reject "$pin" "$work/other-kernel"
jq '.boot_profile="native-dispatch-v1"' "$work/original.json" > "$input/axion-cohort.json"
reject "$(digest "$input/axion-cohort.json")" "$work/vmlinuz"
jq '.evidence_class="diagnostic"' "$work/original.json" > "$input/axion-cohort.json"
reject "$(digest "$input/axion-cohort.json")" "$work/vmlinuz"
jq 'del(.image_bytes["system.img"])' "$work/original.json" > "$input/axion-cohort.json"
reject "$(digest "$input/axion-cohort.json")" "$work/vmlinuz"
cp "$work/original.json" "$input/axion-cohort.json"
jq --arg hash "$(digest "$work/other-kernel")" '.android_bootstrap.payload_sha256=$hash' \
    "$work/signed-kernel.original.json" > "$work/signed-kernel.json"
reject "$pin" "$work/vmlinuz"
jq --arg hash "$(digest "$work/other-kernel")" '.android_bootstrap.vbmeta_system_sha256=$hash' \
    "$work/signed-kernel.original.json" > "$work/signed-kernel.json"
reject "$pin" "$work/vmlinuz"
cp "$work/signed-kernel.original.json" "$work/signed-kernel.json"
printf 'X' | dd of="$input/vbmeta_system.img" conv=notrunc status=none
reject "$pin" "$work/vmlinuz"
echo 'Shared ZIP asset release binding, payload integrity and direct-flash separation passed.'

# Exercise the portable payload plan against the same staged ZIP members.
artifacts=$work/checked
write_sparse() {
    local file=$1 blocks=$2
    printf '%b' "\\x3a\\xff\\x26\\xed\\x01\\x00\\x00\\x00\\x1c\\x00\\x0c\\x00\\x00\\x10\\x00\\x00${blocks}\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00" > "$file"
    printf '%b' "\\xc3\\xca\\x00\\x00${blocks}\\x0c\\x00\\x00\\x00" >> "$file"
}
write_sparse "$artifacts/userdata.img" '\x00\x00\x20\x00'
for name in linux_boot esp fedora_rescue; do write_sparse "$artifacts/$name.img" '\x00\x00\x02\x00'; done
truncate -s 4M "$work/uke_boot_state.img"
files=(userdata.img linux_boot.img esp.img fedora_rescue.img shared-boot.img shared-vbmeta.img shared-vbmeta_system.img)
for file in "${files[@]}"; do
    stored=$(stat -c %s "$artifacts/$file")
    case $file in
        userdata.img) expanded=8589934592 ;;
        linux_boot.img|esp.img|fedora_rescue.img) expanded=536870912 ;;
        *) expanded=$stored ;;
    esac
    jq -nc --arg file "$file" --arg sha "$(digest "$artifacts/$file")" --argjson stored "$stored" \
        --argjson expanded "$expanded" '{key:$file,value:{sha256:$sha,stored_bytes:$stored,expanded_bytes:$expanded}}'
done > "$work/images.jsonl"

jq -n --arg release "$release" --arg receipt_sha "$(digest "$artifacts/shared-android-cohort.json")" \
    --slurpfile images "$work/images.jsonl" '
    {schema_version:1,artifact_kind:"uke-rawhide-super-fastboot",kernel_release:$release,images:($images|from_entries),
     shared_install_assets:{receipt:"shared-android-cohort.json",receipt_sha256:$receipt_sha,
       boot:"shared-boot.img",vbmeta:"shared-vbmeta.img",vbmeta_system:"shared-vbmeta_system.img",fedora_root:"userdata.img"}}
' > "$artifacts/manifest.json"
archive=$work/shared.zip
# The single-OS super payload can exist in the ZIP but may never be selected.
printf 'Android super must stay in place\n' > "$artifacts/super.img"
(
    cd "$artifacts"
    zip -q -1 "$archive" "${files[@]}" manifest.json shared-android-cohort.json super.img
    zip -q -1 "$work/no-optionals.zip" userdata.img shared-boot.img shared-vbmeta.img shared-vbmeta_system.img \
        manifest.json shared-android-cohort.json super.img
)
cat > "$work/minimal.json" <<'JSON'
{"format":"ure-multiboot-plan","request":{"action":"setup","userdata_filesystem":"f2fs"},
 "commands":[{"role":"linux","operation":"install-fedora-root","archive_member":"userdata.img","scope":"original-userdata-only"}],
 "new_rows":[
  {"role":"userdata","label":"userdata","bytes":68719476736},
  {"role":"uke_boot_state","label":"uke_boot_state","bytes":4194304},
  {"role":"linux","label":"linux","bytes":42949672960}]}
JSON
jq '.new_rows += [
  {role:"linux_boot",label:"linux_boot",bytes:536870912},
  {role:"esp",label:"esp",bytes:536870912},
  {role:"fedora_rescue",label:"fedora_rescue",bytes:536870912},
  {role:"linux_swap",label:"linux_swap",bytes:1073741824,partuuid:"3fe8c41f-6bea-4929-a150-8713bc6c2399"}]' "$work/minimal.json" > "$work/full.json"

prepare() {
    bash "$repo/src/image/prepare-shared-payloads.sh" "$1" "$artifacts/manifest.json" "$2" "$work/uke_boot_state.img" "$3" "$4" "${@:5}"
}
prepare "$work/no-optionals.zip" "$work/minimal.json" "$(digest "$work/no-optionals.zip")" "$work/minimal-plan.json"
jq -e --arg state "$(digest "$work/uke_boot_state.img")" '
    ([.fedora[]|[.partition,.source.member]] == [["linux","userdata.img"]]) and
    .swap.mode=="swapfile" and .boot_state.source.sha256==$state and .boot_state.partition_bytes==4194304 and
    .android_userdata.partition=="userdata" and .android_userdata.filesystem=="f2fs" and
    .requires_post_gpt_readback and .shared_boot.requires_installed_android_cohort and
    ([.shared_boot.images[].partition] == ["vbmeta_system","vbmeta","boot"])
' "$work/minimal-plan.json" >/dev/null

prepare "$archive" "$work/minimal.json" "$(digest "$archive")" "$work/minimal-plus-optionals-plan.json"
jq -e '([.fedora[].partition]==["linux"]) and .swap.mode=="swapfile"' "$work/minimal-plus-optionals-plan.json" >/dev/null
prepare "$archive" "$work/full.json" "$(digest "$archive")" "$work/full-plan.json" "$work/linux_swap.img"
jq -e --arg swap "$(digest "$work/linux_swap.img")" '
    ([.fedora[]|select(.source.kind=="zip-member")|[.partition,.source.member]] ==
       [["linux","userdata.img"],["linux_boot","linux_boot.img"],["esp","esp.img"],["fedora_rescue","fedora_rescue.img"]])
    and (.fedora[]|select(.partition=="linux_swap")|
        .partition_bytes==1073741824 and .source=={kind:"verified-bundle",file:"linux_swap.img",sha256:$swap,stored_bytes:4096})
    and .swap.mode=="partition" and ([..|objects|.partition? // empty]|all(.!="super"))
' "$work/full-plan.json" >/dev/null

reject_plan() {
    if prepare "$@" "$work/rejected-plan.json" > "$work/rejected-plan.log" 2>&1; then
        echo 'Unexpected payload plan admission.' >&2
        exit 1
    fi
    [[ ! -e $work/rejected-plan.json ]]
}
reject_plan "$work/no-optionals.zip" "$work/full.json" "$(digest "$work/no-optionals.zip")"
reject_plan "$archive" "$work/minimal.json" "$other"
jq '(.new_rows[]|select(.label=="linux_boot")).bytes = 528482304' "$work/full.json" > "$work/too-small.json"
reject_plan "$archive" "$work/too-small.json" "$(digest "$archive")"
jq '.new_rows += [{role:"super",label:"super",bytes:42949672960}]' "$work/minimal.json" > "$work/wrong-target.json"
reject_plan "$archive" "$work/wrong-target.json" "$(digest "$archive")"
truncate -s 40 "$artifacts/userdata.img"
printf 'X' | dd of="$artifacts/userdata.img" bs=1 seek=15 conv=notrunc status=none
(
    cd "$artifacts"
    zip -q -1 "$work/tampered.zip" "${files[@]}" manifest.json shared-android-cohort.json
)
reject_plan "$work/tampered.zip" "$work/minimal.json" "$(digest "$work/tampered.zip")"
echo 'Shared ZIP payload plan mapping, digests, optional sizes and protected target checks passed.'

# A live setup must have its data phase ready before the GPT sender opens a port.
bundle=$work/live-setup
mkdir "$bundle"
unit=$(printf 'a1%.0s' {1..32})
printf 'UKE-GPT-APPLY 1\n4096 257698037760 setup %s\n' "$unit" > "$bundle/gpt-transaction.bin"
truncate -s "$(( $(stat -c %s "$bundle/gpt-transaction.bin") + 3*(32768+3*4096) ))" "$bundle/gpt-transaction.bin"
cp "$work/uke_boot_state.img" "$bundle/uke_boot_state.img"
cp "$work/minimal-plan.json" "$bundle/payload-plan.json"
state=$(digest "$bundle/uke_boot_state.img")
payload=$(digest "$bundle/payload-plan.json")
jq -n --arg archive "$(digest "$work/no-optionals.zip")" --arg packet "$(digest "$bundle/gpt-transaction.bin")" \
    --arg state "$state" --arg payload "$payload" '
    {schema:1,format:"uke-pc-partition-bundle",action:"setup",
     archive_sha256:$archive,gpt_transaction_sha256:$packet,state_image_sha256:$state,payload_plan_sha256:$payload,
     verified_on_regular_image:true,requires_live_identity_binding:true,applied_to_device:false}
' > "$work/live-manifest.json"

powershell=${PWSH:-pwsh}
expect_setup_refusal() {
    local reason=$1
    shift
    if printf 'NO\n' | "$@" > "$work/setup-refusal.log" 2>&1; then
        echo 'Unexpected live setup admission.' >&2
        exit 1
    fi
    grep -F "$reason" "$work/setup-refusal.log" >/dev/null
}
exercise_apply_guard() {
    local client=$1 reviewed
    shift
    cp "$work/live-manifest.json" "$bundle/partition-bundle.json"
    reviewed=$(digest "$bundle/partition-bundle.json")
    expect_setup_refusal 'Cancelled.' "$client" "$reviewed"
    printf X | dd of="$bundle/uke_boot_state.img" bs=1 seek=0 conv=notrunc status=none
    expect_setup_refusal 'differs from the reviewed bundle.' "$client" "$reviewed"
    cp "$work/uke_boot_state.img" "$bundle/uke_boot_state.img"
    printf '\n' >> "$bundle/payload-plan.json"
    expect_setup_refusal 'differs from the reviewed bundle.' "$client" "$reviewed"
    cp "$work/minimal-plan.json" "$bundle/payload-plan.json"
    jq 'del(.payload_plan_sha256)' "$work/live-manifest.json" > "$bundle/partition-bundle.json"
    expect_setup_refusal 'requires a verified install payload plan.' "$client" "$(digest "$bundle/partition-bundle.json")"
}
apply_shell() { bash "$repo/src/image/apply-gpt-serial.sh" /dev/null "$bundle" "$1"; }
apply_powershell() {
    "$powershell" -NoProfile -File "$repo/configs/images/rawhide-fastboot/apply-gpt.ps1" \
        -Port NONE -BundlePath "$bundle" -ReviewedSha256 "$1"
}
exercise_apply_guard apply_shell
if command -v "$powershell" >/dev/null; then exercise_apply_guard apply_powershell; fi
echo 'Live setup refuses missing or modified payload evidence before opening the serial port.'

# Staging uses only the verified plan's files and publishes them together.
bind_stage_bundle() {
    local archive=$1 selection=$2 layout=$3
    cp "$selection" "$bundle/payload-plan.json"
    jq -n --arg archive "$(digest "$archive")" --arg plan "$(digest "$bundle/payload-plan.json")" \
        --arg state "$(digest "$bundle/uke_boot_state.img")" --slurpfile layout "$layout" '
        {schema:1,format:"uke-pc-partition-bundle",action:"setup",new_rows:$layout[0].new_rows,
         archive_sha256:$archive,payload_plan_sha256:$plan,state_image_sha256:$state,
         verified_on_regular_image:true,requires_live_identity_binding:true,applied_to_device:false}
    ' > "$bundle/partition-bundle.json"
}
stage_shell() {
    bash "$repo/src/image/stage-shared-payloads.sh" "$1" "$bundle" "$(digest "$bundle/partition-bundle.json")" "$2" >/dev/null
}
stage_ps() {
    "$powershell" -NoProfile -File "$repo/configs/images/rawhide-fastboot/stage-shared-payloads.ps1" \
        -Archive "$1" -BundlePath "$bundle" -ReviewedSha256 "$(digest "$bundle/partition-bundle.json")" -OutputPath "$2" >/dev/null
}

exercise_stager() {
    local client=$1 dir=$work/"$1 staging" file
    mkdir "$dir"
    bind_stage_bundle "$archive" "$work/minimal-plus-optionals-plan.json" "$work/minimal.json"
    "$client" "$archive" "$dir/minimal"
    [[ -f $dir/minimal/linux.img && ! -e $dir/minimal/userdata.img ]]
    for file in esp.img linux_boot.img fedora_rescue.img linux_swap.img super.img; do [[ ! -e $dir/minimal/$file ]]; done
    cmp "$bundle/uke_boot_state.img" "$dir/minimal/uke_boot_state.img"
    for file in shared-boot.img shared-vbmeta.img shared-vbmeta_system.img shared-android-cohort.json; do
        cmp "$artifacts/$file" "$dir/minimal/$file"
    done
    jq -e '
        .requires_post_gpt_readback and .requires_installed_android_cohort and
        ([.files[] | select(.phase=="fedora") | [.partition,.file]] == [["linux","linux.img"]])
    ' "$dir/minimal/staged-payloads.json" >/dev/null

    mkdir "$dir/existing"
    printf 'keep\n' > "$dir/existing/user-file"
    if "$client" "$archive" "$dir/existing" > "$dir/refused.log" 2>&1; then exit 1; fi
    [[ $(cat "$dir/existing/user-file") == keep ]]

    bind_stage_bundle "$archive" "$work/full-plan.json" "$work/full.json"
    cp "$work/linux_swap.img" "$bundle/linux_swap.img"
    "$client" "$archive" "$dir/full"
    for file in esp.img linux_boot.img fedora_rescue.img; do cmp "$artifacts/$file" "$dir/full/$file"; done
    cmp "$work/linux_swap.img" "$dir/full/linux_swap.img"
    printf X | dd of="$bundle/linux_swap.img" bs=1 seek=4086 conv=notrunc status=none
    if "$client" "$archive" "$dir/rejected" > "$dir/refused.log" 2>&1; then exit 1; fi
    [[ ! -e $dir/rejected ]]

    jq --arg archive "$(digest "$work/tampered.zip")" '.archive_sha256=$archive' "$work/minimal-plan.json" > "$dir/damaged-image.json"
    bind_stage_bundle "$work/tampered.zip" "$dir/damaged-image.json" "$work/minimal.json"
    if "$client" "$work/tampered.zip" "$dir/rejected" > "$dir/refused.log" 2>&1; then exit 1; fi
    grep -F 'Extracted bytes differ' "$dir/refused.log" >/dev/null
    [[ ! -e $dir/rejected && -z $(find "$dir" -mindepth 1 -maxdepth 1 -name '.uke-payloads*' -print -quit) ]]

    jq '.fedora[0].partition="super"' "$work/minimal-plus-optionals-plan.json" > "$dir/invalid-target.json"
    bind_stage_bundle "$archive" "$dir/invalid-target.json" "$work/minimal.json"
    if "$client" "$archive" "$dir/rejected" > "$dir/refused.log" 2>&1; then exit 1; fi
    [[ ! -e $dir/rejected ]]
}
exercise_stager stage_shell
if command -v "$powershell" >/dev/null; then
    exercise_stager stage_ps
    diff -u <(jq -S . "$work/stage_shell staging/full/staged-payloads.json") \
        <(jq -S . "$work/stage_ps staging/full/staged-payloads.json")
fi
echo 'Verified payload staging preserves the reviewed roles, bytes and existing local files.'

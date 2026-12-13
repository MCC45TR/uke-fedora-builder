#!/usr/bin/env bash
# Reproduce the two boot wrappers attested by the signed core RPM.
set -Eeuo pipefail
[[ $# == 4 ]]
bundle=$1 image=$2 kernel=$3 output=$4
codec=$bundle/boot-image
receipt=$bundle/super-profiles.json
here=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=fastboot-singleboot-layout.sh
# shellcheck disable=SC1091
source "$here/fastboot-singleboot-layout.sh"
fastboot_signed_super_format "$receipt" >/dev/null
release=$(jq -er .kernel_release "$kernel")
image_sha=$(sha256sum "$image" | cut -d ' ' -f1)
jq -e --arg release "$release" --arg image "$image_sha" '
    .schema_version==1 and .kernel_release==$release and .raw_image_sha256==$image and
    .capacity_bytes==100663296 and .seed_contract_bytes==4294967296 and
    .kernel_capability_verified and .original_default_userdata_profile
' "$receipt" > /dev/null
for profile in userdata-super rescue; do
    case $profile in
        userdata-super) file=boot.img; key=userdata_super_sha256;;
        rescue) file=rescue-boot.img; key=rescue_sha256;;
    esac
    sha=$(jq -er --arg key "$key" '.[$key] | select(test("^[a-f0-9]{64}$"))' "$receipt")
    "$codec" create-bootloader-compat "$image" "$output/$file" "$profile"
    (cd "$output"; printf '%s  %s\n' "$sha" "$file" | sha256sum -c --strict)
    "$codec" inspect "$output/$file" | jq -e '
        .header_version==4 and .image_bytes==100663296 and .os_version_encoded==570425768 and
        .ramdisk_bytes==0 and .signature_bytes==0 and (.avb_footer_present|not)
    ' > /dev/null
    "$codec" extract "$output/$file" "$output/readback.Image"
    cmp "$image" "$output/readback.Image"
    unlink "$output/readback.Image"
done
cp "$receipt" "$output/super-profiles.json"

shared=$bundle/shared-signing-input/unified-boot-manifest.json
if [[ -e $shared || -L $shared ]]; then
    [[ -f $shared && ! -L $shared && $(stat -c %s -- "$shared") -le 32768 ]]
    install -m0644 -- "$shared" "$output/shared-kernel-manifest.json"
fi

provision=$bundle/provisioning-images
if [[ -e $provision || -L $provision ]]; then
    [[ -d $provision && ! -L $provision && -f $provision/SHA256SUMS && ! -L $provision/SHA256SUMS ]]
    mkdir "$output/provisioning-images"
    for profile in capture write; do
        file=provision-$profile.img
        record=provision-$profile.json
        [[ -f $provision/$file && ! -L $provision/$file && -f $provision/$record && ! -L $provision/$record ]]
        [[ $(stat -c %s -- "$provision/$file") == 100663296 && $(stat -c %s -- "$provision/$record") -le 16384 ]]
        if [[ $profile == capture ]]; then
            cmdline='senemos.boot=provision-v1 rd.systemd.unit=uke-provision-capture.target'
        else
            cmdline='senemos.boot=provision-write-v1 rd.systemd.unit=uke-provision-write.target'
        fi
        jq -e --arg release "$release" --arg profile "$profile" --arg cmdline "$cmdline" \
            --arg sha256 "$(sha256sum < "$provision/$file" | cut -d ' ' -f 1)" '
            .schema_version==1 and .release==$release and .profile==$profile and .cmdline==$cmdline and
            .sha256==$sha256 and .bytes==100663296 and (.initramfs_sha256|type=="string" and test("^[a-f0-9]{64}$"))
        ' "$provision/$record" >/dev/null
        "$codec" inspect "$provision/$file" | jq -e '
            .header_version==4 and .image_bytes==100663296 and .os_version_encoded==570425768 and
            .ramdisk_bytes==0 and .signature_bytes==0 and (.avb_footer_present|not)
        ' >/dev/null
        cp --reflink=auto -- "$provision/$file" "$provision/$record" "$output/provisioning-images/"
    done
    (cd "$output/provisioning-images"; sha256sum provision-{capture,write}.{img,json} > SHA256SUMS)
    cmp "$provision/SHA256SUMS" "$output/provisioning-images/SHA256SUMS"
fi

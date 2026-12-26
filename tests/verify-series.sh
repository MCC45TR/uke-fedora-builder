#!/usr/bin/env bash
set -Eeuo pipefail
tree=$(cd "$(dirname "$0")/.." && pwd)
source "$tree/src/public/profile.sh"
source "$tree/src/public/channel.sh"
channel=${IMAGE_CHANNEL:-stable}
public_channel "$channel" "$tree/configs/public-build.json"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
core=$(printf '%064d' 1)
login_shell=${IMAGE_SHELL:-bash}
layouts=(singb multib)
if [[ ${IMAGE_LAYOUTS:-all} == singb ]]; then layouts=(singb); fi
for desktop in kde-plasma gnome; do
    for boot in "${layouts[@]}"; do
        image_profile rawhide "$desktop" "$login_shell" ext4 "$boot" "$channel"
        dir=$work/$channel-$desktop-$boot
        mkdir -p "$dir/payload"
        cd "$dir/payload"
        image_profile_json | jq --arg sha "$core" --arg repo "mcc45tr/$PUBLIC_PROJECT" --arg key "$PUBLIC_FINGERPRINT" '{
            image_profile:.,channel:.channel,filesystem:.filesystem,default_shell:.shell,
            shared_core_sha256:$sha,kernel_repository:$repo,kernel_key_fingerprint:$key,
            kernel_rpm_signature:"verified COPR signature",physical_boot_tested:false,
            cohort_validation:{final_filesystem_hashes_verified:true},root_used_bytes:1,root_raw_bytes:2,
            kernel_release:"7.3.8",kernel_source_commit:("b"*40),rpm_version_release:"7.3.8-1",
            rpm_dist:".fc46",payload_sha256:("c"*64), boot_profile:"userdata-super",
            partition:"userdata", targets:["esp","linux"],direct_fastboot:false} |
            if .channel=="dev" then
                .kernel_family="senemos-uke-linux-kernel-mainline-dev" |
                .root_encryption={encrypted_at_install:false,control_qt:(.image_profile.desktop=="kde-plasma"),
                    control_gtk:(.image_profile.desktop=="gnome"),automatic_unlock:"hwkm",
                    requires_compatible_slots:true,plasma_setup:(.image_profile.desktop=="kde-plasma")}
            else . end' >manifest.json
        if [[ $boot == singb ]]; then
            touch README.txt boot.img rescue-boot.img dtbo.img super.img super_empty.img userdata.img android-info.txt
            if [[ ${IMAGE_PLASMA_BOTH_SLOTS:-false} == true && $desktop == kde-plasma ]]; then
                touch boot-a.img boot-b.img
                jq '.targets=["super","userdata","dtbo_a","dtbo_b","boot_a","boot_b"]' manifest.json > updated.json
                mv updated.json manifest.json
                cp "$tree/configs/images/rawhide-fastboot/fastboot-info-both-slots.txt.in" fastboot-info.txt
            else
                cp "$tree/configs/images/rawhide-fastboot/fastboot-info.txt" .
            fi
            cp README.txt ..
        else
            touch esp.img install.ps1 install.sh linux.img
        fi
        sha256sum ./* | sed 's|  [.]/*|  |' > ../checks
        mv ../checks SHA256SUMS
# shellcheck disable=SC2119
        name=$(image_archive_name)
        zip -q "../$name" ./*
        cp manifest.json ..
        cd ..
        files=("$name")
        if [[ $boot == singb ]]; then files+=(README.txt); fi
        sha256sum "${files[@]}" manifest.json > SHA256SUMS
    done
done
verify() { bash "$tree/scripts/verify-series.sh" "$work" rawhide "$channel" "$core"; }
verify
if [[ ${IMAGE_PLASMA_BOTH_SLOTS:-false} == true ]]; then
    if IMAGE_PLASMA_BOTH_SLOTS=false verify >/dev/null 2>&1; then exit 1; fi
fi
if [[ $channel == dev && $boot == singb ]]; then
    cp manifest.json saved.json
    for change in 'del(.root_encryption)' '.root_encryption.control_qt=true' '.root_encryption.control_gtk=false'; do
        jq "$change" saved.json >payload/manifest.json
        cp payload/manifest.json .
        (cd payload && sha256sum ./* | sed 's|  [.]/*|  |' | grep -v '  SHA256SUMS$' >../checks)
        mv checks payload/SHA256SUMS
        zip -q -j "$name" payload/manifest.json payload/SHA256SUMS
        sha256sum "${files[@]}" manifest.json > SHA256SUMS
        if verify >/dev/null 2>&1; then exit 1; fi
    done
    cp saved.json manifest.json
    cp saved.json payload/manifest.json
    zip -q -j "$name" payload/manifest.json
fi
: > payload/SHA256SUMS
zip -q -j "$name" payload/SHA256SUMS
sha256sum "${files[@]}" manifest.json > SHA256SUMS
if verify >/dev/null 2>&1; then exit 1; fi
mv "$name" ../missing.zip
if verify >/dev/null 2>&1; then exit 1; fi
echo 'Incomplete series and missing internal checksums refused.'

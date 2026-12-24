#!/usr/bin/env bash
# Independent post-download verification. No archive is extracted to disk.
set -Eeuo pipefail
export LC_ALL=C
[[ $# == 4 && $4 =~ ^[a-f0-9]{64}$ ]]
tree=$(cd "$(dirname "$0")/.." && pwd)
source "$tree/src/public/profile.sh"
source "$tree/src/public/channel.sh"
public_channel "$3" "$tree/configs/public-build.json"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
identity=''
login_shell=${IMAGE_SHELL:-bash}
case $login_shell in bash|fish|zsh) ;; *) exit 2;; esac
case ${IMAGE_LAYOUTS:-all} in
    all) layouts=(singb multib);;
    singb) layouts=(singb);;
    *) exit 2;;
esac
shopt -s nullglob
desktops=(kde-plasma gnome)
if [[ ${IMAGE_DESKTOP:-} == kde-plasma && $3 == stable && ${IMAGE_LAYOUTS:-all} == singb ]]; then desktops=(kde-plasma); fi
if [[ $3 == dev && ${IMAGE_LAYOUTS:-all} == singb ]]; then desktops=(kde-plasma kde-mobile gnome); fi
for desktop in "${desktops[@]}"; do
    for boot in "${layouts[@]}"; do
        image_profile "$2" "$desktop" "$login_shell" ext4 "$boot" "$3"
        [[ -z $PROFILE_BLOCK ]]
        dir=$1/$3-$desktop-$boot
        zips=("$dir"/*.zip)
        [[ ${#zips[@]} == 1 ]]
        zip=${zips[0]}
        [[ ${zip##*/} =~ ^${PROFILE_DISTRO}-${desktop}-${login_shell}-ext4-${boot}-[0-9]{6}-([01][0-9]|2[0-3])[0-5][0-9]\.zip$ ]]
        # Recompute the entire outer list. Never let a downloaded checksum
        # file choose which host paths to open.
        outer=("${zip##*/}")
        if [[ $boot == singb ]]; then outer+=(README.txt); fi
        (cd "$dir"; sha256sum "${outer[@]}" manifest.json | cmp - SHA256SUMS)
        unzip -tq "$zip"
        unzip -Z1 "$zip" > "$work/members"
        awk '!/^[A-Za-z0-9_.-]+$/ || /[.][.]/ || seen[$0]++ {exit 1}' "$work/members"
        unzip -p "$zip" SHA256SUMS > "$work/list"
        [[ -s $work/list && $(tail -c1 "$work/list" | wc -l) == 1 ]]
        awk 'NF!=2 || $2=="SHA256SUMS" {exit 1} {print $2}' "$work/list" > "$work/covered"
        printf '%s\n' SHA256SUMS >> "$work/covered"
        diff -u <(sort "$work/covered") <(sort "$work/members")
        unzip -p "$zip" manifest.json | cmp - "$dir/manifest.json"
        jq -e --arg shell "$login_shell" --arg distro "$PROFILE_DISTRO" --arg boot "$boot" --arg desktop "$desktop" --arg sha "$4" --arg channel "$3" \
            --arg repo "mcc45tr/$PUBLIC_PROJECT" --arg key "$PUBLIC_FINGERPRINT" '
            .image_profile.distro==$distro and .image_profile.channel==$channel and .image_profile.filesystem=="ext4" and .image_profile.shell==$shell and
            .image_profile.boot==$boot and .image_profile.desktop==$desktop and
            .channel==$channel and (if $desktop=="kde-mobile" then .shared_core_sha256==null and .account_setup=="mobile-test-account" and .credentials_included==true and .release_eligible==false and .autologin_enabled==false else .shared_core_sha256==$sha end) and .kernel_repository==$repo and
            .kernel_key_fingerprint==$key and .kernel_rpm_signature=="verified COPR signature" and
            (if ($channel=="dev" or .kernel_display_name=="7.3.9-72-senemos") and $boot=="singb" then
                .kernel_family=="senemos-uke-linux-kernel-mainline-dev" and
                (if $desktop=="kde-plasma" then (.kstage_nevra|test("^uke-kstage-[0-9].*[.]aarch64$")) else .kstage_nevra=="" end) and
                .root_encryption.encrypted_at_install==false and
                .root_encryption.control_qt==($desktop!="gnome") and
                .root_encryption.control_gtk==($desktop=="gnome") and
                .root_encryption.plasma_setup==($desktop=="kde-plasma") and
                .root_encryption.automatic_unlock=="hwkm" and .root_encryption.requires_compatible_slots==true
             else true end) and
            .filesystem=="ext4" and .default_shell==$shell and .cohort_validation.final_filesystem_hashes_verified==true and
            (.root_used_bytes|type=="number") and .root_used_bytes>0 and .root_used_bytes<=.root_raw_bytes and .physical_boot_tested==false and
            (if $boot=="multib" then .targets==["esp","linux"] and .direct_fastboot==false
             else .boot_profile=="userdata-super" and .partition=="userdata" end)' "$dir/manifest.json" >/dev/null
        sha256sum "$zip"
        jq -c '{image_profile,kernel_release,kstage_nevra,account_setup}' "$dir/manifest.json"
        current=$(jq -ce '[.kernel_release,.kernel_source_commit,.rpm_version_release,.rpm_dist,.payload_sha256] |
            select(all(.[];type=="string" and length>0))' "$dir/manifest.json")
        [[ -z $identity || $identity == "$current" ]]
        identity=$current
        if [[ $boot == multib ]]; then
            diff -u <(printf '%s\n' SHA256SUMS esp.img install.ps1 install.sh linux.img manifest.json) <(unzip -Z1 "$zip" | sort)
        else
            for member in boot.img rescue-boot.img dtbo.img super.img super_empty.img userdata.img android-info.txt; do
                grep -Fqx "$member" "$work/members"
            done
            unzip -p "$zip" README.txt | cmp - "$dir/README.txt"
            fastboot_plan=fastboot-info.txt
            if jq -e '.targets==["super","userdata","dtbo_a","dtbo_b","boot_a","boot_b"]' "$dir/manifest.json" >/dev/null; then
                [[ $3 == dev && $desktop == kde-plasma ]]
                for member in boot-a.img boot-b.img; do grep -Fqx "$member" "$work/members"; done
                fastboot_plan=fastboot-info-both-slots.txt.in
            fi
            unzip -p "$zip" fastboot-info.txt | cmp - "$tree/configs/images/rawhide-fastboot/$fastboot_plan"
        fi
        while read -r digest member; do
            [[ $digest =~ ^[0-9a-f]{64}$ && $member =~ ^[A-Za-z0-9._/-]+$ && $member != /* && $member != *..* ]]
            [[ $(unzip -p "$zip" "$member" | sha256sum | cut -d' ' -f1) == "$digest" ]]
        done < "$work/list"
    done
done
printf 'All selected images share the same signed kernel.\n'

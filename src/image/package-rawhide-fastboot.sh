#!/usr/bin/env bash
# Assemble the final ZIP on GitHub from the verified desktop and rescue jobs.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ ( $# == 8 || $# == 9 ) && -d $1 && -d $2 && ! -e $3 && ! -L $3 ]]
desktop=$(realpath "$1") components=$(realpath "$2") output=$(realpath -m "$3")
repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
# shellcheck source=fastboot-singleboot-layout.sh
# shellcheck disable=SC1091
source "$repo/src/image/fastboot-singleboot-layout.sh"
release=$4 evr=$5 source=$6 channel=$7 desktop_profile=$8
test_key=${9:-}
[[ $# == 8 || -f $test_key ]]
[[ $source =~ ^[0-9a-f]{40}$ ]]
# shellcheck source=../public/cohort.sh
# shellcheck disable=SC1091
source "$repo/src/public/cohort.sh"
source "$repo/src/public/profile.sh"
image_profile "$(jq -er .fedora_release "$desktop/manifest.json")" "$desktop_profile" \
    "$(jq -er .default_shell "$desktop/manifest.json")" "$(jq -er .filesystem "$desktop/manifest.json")" singleboot "$channel"
[[ -z $PROFILE_BLOCK && $PROFILE_FS == ext4 ]]
desktop_profile=$PROFILE_SESSION channel=$PROFILE_CHANNEL
kernel_profile=$(cohort_fastboot_profile "$evr" "$release" "$channel")

case $desktop_profile in
    kde) desktop_name='KDE Plasma' ;;
    gnome) desktop_name=GNOME ;;
    plasma-mobile) desktop_name="KDE Mobile" ;;
    *) exit 1;;
esac
[[ -r /usr/share/zoneinfo/Europe/Istanbul ]]
profile=$repo/configs/images/rawhide-fastboot
(cd "$desktop"; sha256sum -c --strict SHA256SUMS)
for dir in super-boots super-seed; do (cd "$components/$dir"; sha256sum -c --strict SHA256SUMS); done
mkdir "$output"
work=$(mktemp -d "${output%/*}/stable-super-archive.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
for file in userdata.img dtbo.img; do ln -s "$desktop/$file" "$work/$file"; done
dtbo_sha=74958f51ed384f86e542fefe42c2252c4f309339df5c0850287e983db89fcfda
jq -e --arg hash "$dtbo_sha" '
    .schema_version==1 and .dtbo_sha256==$hash and .common_dtbo and
    .reconstructed_flattened_source and (.automatic_partition_writes|not)
' "$desktop/dtbo-source-cohort.json" >/dev/null
jq --arg hash "$dtbo_sha" --slurpfile dtbo "$desktop/dtbo-source-cohort.json" \
    '. + {dtbo_sha256:$hash,dtbo_source:$dtbo[0]}' "$desktop/manifest.json" > "$work/desktop.json"
desktop_manifest=$work/desktop.json
boots=$components/super-boots
seed=$components/super-seed
# shellcheck source=fastboot-singleboot-layout.sh
# shellcheck disable=SC1091
source "$repo/src/image/fastboot-singleboot-layout.sh"
fastboot_rescue_kernel "$seed/rescue-source/kernel-info.json"
jq -e --slurpfile rescue "$seed/rescue-source/kernel-info.json" --arg channel "$channel" \
    --arg release "$release" --arg evr "$evr" --arg source "$source" --arg builder "${DESKTOP_BUILDER:-}" --arg desktop "$desktop_profile" \
    --arg kernel_profile "$kernel_profile" '
    .channel==$channel and .fedora_release=="rawhide" and .architecture=="aarch64" and
    .device=="uke" and .desktop==$desktop and (.default_shell|IN("bash","zsh","fish")) and .mode=="singleboot" and
    .partition=="userdata" and .filesystem=="ext4" and .root_raw_bytes==8589934592 and
    ($builder|test("^[0-9a-f]{40}$")) and .builder_commit==$builder and
    .cohort_validation.final_filesystem_hashes_verified and .independent_aosp_decoder_verified and
    .selinux_policy_contexts_verified and (.device_private_data_included|not) and
    (if $desktop=="plasma-mobile" and $channel=="dev" then
        .account_setup=="mobile-test-account" and .credentials_included==true and .release_eligible==false and
        .ssh_enabled==false and .root_password_locked==true and .autologin_enabled==false
     else .credentials_included==false end) and
    (if $desktop=="cutefish" then .account_setup=="uke-cutefish-firstboot" and
      .firstboot_backend_input_tests and .systemd_units_verified and .root_password_locked and
      .autologin_enabled==false else true end) and
    (if $desktop=="gnome" then .account_setup=="gnome-initial-setup" else true end) and
    .kernel_release==$release and (.rpm_version_release+.rpm_dist)==$evr and .kernel_source_commit==$source and
    .kernel_profile==$kernel_profile and .kernel_rpm_signature=="verified COPR signature" and
    ($rescue[0] as $k | .kernel_release==$k.kernel_release and .kernel_source_commit==$k.kernel_source_commit and
        .payload_sha256==$k.payload_sha256 and .rpm_version_release==$k.rpm_version_release and .rpm_dist==$k.rpm_dist and
        .kernel_profile==$k.kernel_profile and .kernel_family==$k.kernel_family and .kernel_repository==$k.kernel_repository and
        .kernel_key_fingerprint==$k.kernel_key_fingerprint and .kernel_rpm_signature==$k.kernel_rpm_signature)
' "$desktop_manifest" >/dev/null
super_format=$(fastboot_signed_super_format "$boots/super-profiles.json")
super_bytes=4294967296
super_size='4 GiB'
super_roles='The super seed grows in place, allocating about 80% to linux_swap and 20% to FEDORA_RESCUE.'
if [[ $super_format == esp ]]; then
    super_bytes=$(fastboot_esp_seed_bytes)
    super_size='6.25 GiB'
    super_roles='The super seed grows in place. The 768 MiB FAT32 FEDORA_ESP volume comes from the Live Rescue allocation. Boot firmware must expose this logical volume to use it.'
fi
super_layout=$(fastboot_super_layout "$super_bytes" seed "$super_format")
[[ $(jq -Sc . "$seed/super-layout.json") == "$(jq -Sc . <<< "$super_layout")" ]]
jq -e --argjson layout "$super_layout" '
    .liblp_three_slot_readback and .independent_aosp_decode and .both_logical_payloads_byte_matched and
    .layout==$layout and (if $layout.schema_version==4 then .all_logical_payloads_byte_matched and
        .esp_fat32_readback_verified and (.esp_raw_sha256|test("^[a-f0-9]{64}$"))
        else true end)
' "$seed/super-composition.json" >/dev/null
jq -e --slurpfile super "$seed/super-composition.json" '
    .seed_super_sparse_sha256==$super[0].super_sparse_sha256 and .rescue_raw_sha256==$super[0].rescue_raw_sha256 and
    .source_scripts_verified and .unit_files_verified and .locked_root_verified and .human_account_absent and
    .activation_links_verified and .inspection_read_only
' "$seed/rescue-console-readback.json" >/dev/null
ln -s "$seed/super.img" "$work/super.img"
bash "$repo/src/image/compose-super-empty.sh" "$seed/super-layout.json" "$work/super_empty.img"
# Check the metadata-only entry against each independent readback of super.img.
lp_projection='{partitions:(.partitions|sort_by(.name)),groups:(.groups|sort_by(.name)),block_devices,super_device}'
lpdump --json "$work/super_empty.img" | jq -Sc "$lp_projection" > "$work/empty-layout.json"
for slot in 0 1 2; do
    jq -Sc "$lp_projection" "$seed/lp-slot-$slot.json" | cmp - "$work/empty-layout.json"
done
hash() { sha256sum "$1" | cut -d ' ' -f1; }
[[ $(hash "$work/dtbo.img") == "$(jq -er .dtbo_sha256 "$desktop_manifest")" ]]
[[ $(hash "$work/userdata.img") == "$(jq -er .root_sparse_sha256 "$desktop_manifest")" ]]
boot_source_sha=$(jq -er .userdata_super_sha256 "$boots/super-profiles.json")
rescue_source_sha=$(jq -er .rescue_sha256 "$boots/super-profiles.json")
[[ $(hash "$work/super.img") == "$(jq -er .super_sparse_sha256 "$seed/super-composition.json")" ]]
(( $(stat -Lc %s "$work/dtbo.img") <= 25165824 ))
# Verify that the reused desktop root has the native swap manager and that its
# kernel matches the signed wrappers rather than trusting its filename.
simg2img "$work/userdata.img" "$work/userdata.raw"
[[ $(stat -c %s "$work/userdata.raw") == 8589934592 ]]
[[ $(hash "$work/userdata.raw") == "$(jq -er .root_raw_sha256 "$desktop_manifest")" ]]
debugfs -R "dump /usr/lib/modules/$release/vmlinuz $work/vmlinuz" "$work/userdata.raw"
[[ $(hash "$work/vmlinuz") == "$(jq -er .raw_image_sha256 "$boots/super-profiles.json")" ]]
if [[ $release != 7.4.5-senemos ]]; then
    grep -aFq 'Uke ABL DT: using firmware ramoops layout' "$work/vmlinuz"
fi
debugfs -R 'cat /etc/systemd/system/uke-swap-ready.service' "$work/userdata.raw" |
    grep -Fx 'ExecStart=/usr/bin/uke-control swap apply'
debugfs -R 'stat /usr/libexec/uke-control/super-swap/prepare.sh' "$work/userdata.raw" |
    grep -Eq 'Type: regular[[:space:]]+Mode:[[:space:]]+0755'
root_uuid=$(jq -er '
    if .cohort_validation | has("root_filesystem_uuid") then
        .cohort_validation.root_filesystem_uuid | select(type == "string" and length > 0)
    else "" end
' "$desktop_manifest")
public_fastboot_verify_root "$work/userdata.raw" "$root_uuid"
shared_input=false
readback_gms=false
if [[ -v UKE_SHARED_FASTBOOT_RECEIPT_SHA256 || -e $components/shared-boot || -L $components/shared-boot ]]; then
    [[ -n $root_uuid && -d $components/shared-boot && ! -L $components/shared-boot ]]
    if ! debugfs -R "stat /usr/lib/modules/$release/uke-boot-selector" "$work/userdata.raw" |
        grep -E 'Type: regular[[:space:]]+Mode:[[:space:]]+0755' >/dev/null; then
        printf '%s\n' 'The Fedora root must contain the boot selector from its signed kernel RPM.' >&2
        exit 1
    fi
    if ! debugfs -R 'cat /etc/systemd/system/uke-root-capacity.service' "$work/userdata.raw" |
        grep -Fx 'ExecStart=/usr/libexec/uke-control/ukectl verify-root-capacity' >/dev/null; then
        printf '%s\n' 'Rebuild the Fedora root with Uke Control support for the separate Linux partition.' >&2
        exit 1
    fi
    if [[ $desktop_profile == kde ]] &&
        ! debugfs -R 'stat /usr/libexec/uke-control-qt/boot-selector-settings' "$work/userdata.raw" |
            grep -E 'Type: regular[[:space:]]+Mode:[[:space:]]+0755' >/dev/null; then
        printf '%s\n' 'Rebuild the KDE Plasma root with Uke Control boot selector settings installed.' >&2
        exit 1
    fi
    provision=$boots/provisioning-images
    if [[ ! -d $provision || -L $provision || ! -f $provision/SHA256SUMS || -L $provision/SHA256SUMS ]]; then
        printf 'The Android + Fedora ZIP requires both provisioning profiles from the matching signed kernel.\n' >&2
        exit 1
    fi
    bash "$repo/src/image/stage-shared-fastboot.sh" "$components/shared-boot" \
        "${UKE_SHARED_FASTBOOT_RECEIPT_SHA256:?Missing independent Android boot receipt digest}" "$release" "$work/vmlinuz" \
        "$boots/shared-kernel-manifest.json" "$work"
    shared_input=true
    shared_profile=$(jq -er '.profile_id // "legacy"' "$work/shared-android-cohort.json")
    if [[ $shared_profile == axionos-2.9-20261208-gms-uke ]]; then readback_gms=true; fi
    (
        cd "$provision"
        sha256sum provision-{capture,write}.{img,json} | cmp - SHA256SUMS
    )
    for role in capture write; do
        file=provision-$role.img
        record=provision-$role.json
        [[ -f $provision/$file && ! -L $provision/$file && -f $provision/$record && ! -L $provision/$record ]]
        [[ $(stat -c %s -- "$provision/$file") == 100663296 && $(stat -c %s -- "$provision/$record") -le 16384 ]]
        jq -e --arg release "$release" --arg profile "$role" --arg sha256 "$(hash "$provision/$file")" '
            .schema_version==1 and .release==$release and .profile==$profile and .sha256==$sha256 and .bytes==100663296
        ' "$provision/$record" >/dev/null
        ln -s "$provision/$file" "$work/$file"
        install -m644 -- "$provision/$record" "$work/$record"
    done
fi
if jq -e 'has("optional_linux_boot")' "$desktop_manifest" >/dev/null; then
    linux_boot_uuid=$(jq -er .optional_linux_boot.uuid "$desktop_manifest")
    public_ext4_uuid_valid "$linux_boot_uuid"
    [[ $(hash "$desktop/linux_boot.img") == "$(jq -er .optional_linux_boot.sparse_sha256 "$desktop_manifest")" &&
       $(jq -er .optional_linux_boot.expanded_bytes "$desktop_manifest") == 536870912 ]]
    [[ $(debugfs -R 'cat /usr/lib/senemos/shared-boot/boot-filesystem.uuid' "$work/userdata.raw") == "$linux_boot_uuid" ]]
    ln -s "$desktop/linux_boot.img" "$work/linux_boot.img"
    simg2img "$work/linux_boot.img" "$work/linux_boot.raw"
    [[ $(stat -c %s "$work/linux_boot.raw") == 536870912 &&
       $(blkid -p -s LABEL -o value "$work/linux_boot.raw") == UKE_BOOT ]]
    public_ext4_verify_root_uuid "$work/linux_boot.raw" "$linux_boot_uuid"
    unlink "$work/linux_boot.raw"
fi
if [[ -n $root_uuid ]] &&
   debugfs -R 'stat /usr/lib/systemd/system-generators/uke-shared-mount' "$work/userdata.raw" |
       grep -E 'Type: regular[[:space:]]+Mode:[[:space:]]+0755' >/dev/null; then
    truncate -s 512M "$work/esp.raw"
    mkfs.fat -F 32 -S 4096 -s 1 -n UKE_ESP "$work/esp.raw"
    img2simg "$work/esp.raw" "$work/esp.img"
    simg2img "$work/esp.img" "$work/esp-readback.raw"
    cmp "$work/esp.raw" "$work/esp-readback.raw"
    [[ $(blkid -p -s VERSION -o value "$work/esp-readback.raw") == FAT32 &&
       $(blkid -p -s LABEL -o value "$work/esp-readback.raw") == UKE_ESP ]]
    unlink "$work/esp.raw"
    unlink "$work/esp-readback.raw"
fi
debugfs -R 'cat /etc/systemd/system/uke-root-capacity.service' "$work/userdata.raw" |
    grep -Fx 'Requires=systemd-growfs-root.service'
debugfs -R 'cat /etc/senemos/kernel-update.conf' "$work/userdata.raw" | grep -Fx 'automatic=1'
debugfs -R 'cat /etc/senemos/userdata-update.conf' "$work/userdata.raw" | grep -Fx 'automatic=1'
encryption=null
both_slots=${UKE_FASTBOOT_BOTH_SLOTS:-false}
[[ $both_slots == true || $both_slots == false ]]
if [[ $both_slots == true ]]; then
    [[ $channel == dev && $desktop_profile == kde && $shared_input == false && -z $test_key ]]
fi
if [[ $channel == dev ]]; then
    debugfs -R 'cat /etc/uke-control/channel' "$work/userdata.raw" | grep -Fx dev
    debugfs -R 'cat /etc/yum.repos.d/uke-selected.repo' "$work/userdata.raw" |
        grep -Fx 'baseurl=https://download.copr.fedorainfracloud.org/results/mcc45tr/uke-linux-dev/fedora-rawhide-$basearch/'
    enrollment=false
    support=(/usr/bin/{cryptsetup,dmsetup,uke-control,pkexec} /usr/lib/dracut/dracut-install
        /usr/libexec/senemos-uke/"$release"/{root-setup,root-policy,root-convert,root-shutdown,uke-hwkm-luks})
    if [[ $desktop_profile == gnome ]]; then
        support+=(/usr/bin/uke-gnome-keyboard-rs /usr/share/gnome-shell/extensions/uke-keyboard@senemos.org/slide.js
            /usr/share/glib-2.0/schemas/99_uke-gnome-keyboard.gschema.override)
        debugfs -R "cat /usr/share/glib-2.0/schemas/99_uke-gnome-keyboard.gschema.override" "$work/userdata.raw" |
            grep -F "uke-keyboard@senemos.org"
        support+=(/usr/bin/uke-control-gtk /usr/share/applications/org.uke.Control.Gtk.desktop
            /usr/libexec/uke-control-gtk/root-encryption /usr/lib/pam.d/uke-gtk-root-encryption
            /usr/share/polkit-1/actions/org.senemos.uke.gtk-root-encryption.policy)
        for path in /usr/bin/uke-control-qt /usr/share/applications/org.uke.ControlQt.desktop /etc/uke-first-encryption; do
            if debugfs -R "stat $path" "$work/userdata.raw" 2>/dev/null | grep -q '^Inode:'; then
                echo "Unexpected Plasma component in GNOME userdata: $path" >&2
                exit 1
            fi
        done
    else
        support+=(/usr/bin/uke-control-qt /usr/share/applications/org.uke.ControlQt.desktop
            /usr/libexec/uke-control-qt/root-encryption /usr/lib/pam.d/uke-root-encryption
            /usr/share/polkit-1/actions/org.senemos.uke.root-encryption.policy)
        if [[ $desktop_profile == plasma-mobile ]]; then
            support+=(/etc/plasma-setup-done)
            debugfs -R 'cat /etc/passwd' "$work/userdata.raw" |
                awk -F: '$3>=1000 && $3<65534 {n++; if ($1=="fedora" && $3==1000 && $6=="/home/fedora" && $7~/^\/(usr\/)?bin\/fish$/) ok=1} END {exit !(ok && n==1)}'
            debugfs -R 'cat /etc/shadow' "$work/userdata.raw" |
                awk -F: '$1=="fedora" && $2~/^\$6\$/ {ok=1} $1=="root" && $2~/^[!*]/ {locked=1} END {exit !(ok && locked)}'
            debugfs -R 'cat /etc/plasmalogin.conf' "$work/userdata.raw" |
                grep -Fx 'PreselectedSession=/usr/share/wayland-sessions/plasma-mobile.desktop'
        else
            enrollment=true
            support+=(/usr/share/plasma/packages/org.uke.plasmasetup.encryption/contents/ui/main.qml
                /usr/libexec/uke-control-qt/first-setup-ready /etc/uke-first-encryption)
            if [[ $both_slots == true ]]; then
                support+=(/usr/lib/systemd/system/uke-managed-firmware.service
                    /usr/lib/modprobe.d/uke-managed-firmware.conf)
            fi
        fi
    fi
    for path in /usr/bin/kstage-reload /usr/libexec/kstage-drop-target /usr/lib64/qt6/plugins/kwin/effects/configs/kwin_ukestage_config.so; do
        if [[ $desktop_profile == kde ]]; then
            support+=("$path")
        elif debugfs -R "stat $path" "$work/userdata.raw" 2>/dev/null | grep '^Inode:'; then
            echo "Unexpected KStage file in $desktop_profile: $path" >&2
            exit 1
        fi
    done
    if [[ $desktop_profile == plasma-mobile ]]; then
        support+=(/usr/share/wayland-sessions/plasma-mobile.desktop /usr/share/plasma/look-and-feel/org.fedoraproject.fedora.mobile/metadata.json)
    fi
    for path in "${support[@]}"; do
        debugfs -R "stat $path" "$work/userdata.raw" | grep -E '^Inode: +[0-9]+ +Type: regular ' ||
            { echo "Missing required file in userdata: $path" >&2; exit 1; }
    done
    encryption=$(jq -nc --argjson setup "$enrollment" --arg desktop "$desktop_profile" '{encrypted_at_install:false,control_qt:($desktop!="gnome"),control_gtk:($desktop=="gnome"),
        plasma_setup:$setup,automatic_unlock:"hwkm",requires_compatible_slots:true}')
    debugfs -R "stat /etc/systemd/system/graphical.target.wants/uke-userdata-accept.service" "$work/userdata.raw" |
        grep -F 'Fast link dest: "/usr/lib/systemd/system/uke-userdata-accept.service"'
    debugfs -R "cat /usr/lib/systemd/system/uke-userdata-accept.service" "$work/userdata.raw" |
        grep -Fx "ExecStart=/usr/bin/uke-kernel-update boot-watch"
    if [[ $both_slots == true ]]; then
        debugfs -R 'stat /usr/lib/systemd/system/multi-user.target.wants/uke-managed-firmware.service' "$work/userdata.raw" |
            grep -F 'Fast link dest: "../uke-managed-firmware.service"'
        debugfs -R 'cat /usr/lib/modprobe.d/uke-managed-firmware.conf' "$work/userdata.raw" |
            grep -Fx 'blacklist hid_nanosic_uke'
        debugfs -R "dump /usr/libexec/senemos-uke/$release/root-policy $work/root-policy" "$work/userdata.raw"
        [[ $(bash "$work/root-policy" --minimum-charge encrypt-first-setup) == 36 ]]
        if bash "$work/root-policy" --minimum-recovery-length encrypt-first-setup >/dev/null; then
            [[ $(bash "$work/root-policy" --minimum-recovery-length encrypt-first-setup) == 12 ]]
        fi
    fi
fi
unlink "$work/userdata.raw"
boot_avb=false
if [[ -n $test_key ]]; then
    bash "$repo/src/image/sign-fastboot-boot.sh" "$boots/boot.img" "$boot_source_sha" "$work/boot.img" "$test_key"
    bash "$repo/src/image/sign-fastboot-boot.sh" "$boots/rescue-boot.img" "$rescue_source_sha" "$work/rescue-boot.img" "$test_key"
    boot_avb=true
else
    [[ $(hash "$boots/boot.img") == "$boot_source_sha" && $(hash "$boots/rescue-boot.img") == "$rescue_source_sha" ]]
    [[ $(stat -Lc %s "$boots/boot.img") == 100663296 && $(stat -Lc %s "$boots/rescue-boot.img") == 100663296 ]]
    for file in boot.img rescue-boot.img; do ln -s "$boots/$file" "$work/$file"; done
fi
files=(boot.img dtbo.img rescue-boot.img super.img userdata.img)
if [[ $both_slots == true ]]; then
    for slot in a b; do
        bash "$repo/src/image/annotate-userdata-boot-slot.sh" "$boots/boot.img" "$boot_source_sha" "$slot" "$work/boot-$slot.img"
        files+=("boot-$slot.img")
    done
fi
if [[ -e $work/linux_boot.img ]]; then files+=(linux_boot.img); fi
if [[ -e $work/esp.img ]]; then files+=(esp.img); fi
if [[ $shared_input == true ]]; then files+=(shared-boot.img shared-vbmeta.img shared-vbmeta_system.img); fi
if [[ $shared_input == true ]]; then files+=(provision-capture.img provision-write.img); fi
for file in "${files[@]}"; do
    stored=$(stat -Lc %s "$work/$file")
    case $file in
        super.img) expanded=$super_bytes;;
        userdata.img) expanded=8589934592;;
        linux_boot.img|esp.img) expanded=536870912;;
        *) expanded=$stored;;
    esac
    jq -nc --arg file "$file" --arg hash "$(hash "$work/$file")" --argjson stored "$stored" --argjson expanded "$expanded" '
        {key:$file,value:{sha256:$hash,stored_bytes:$stored,expanded_bytes:$expanded}}
    '
done > "$work/images.jsonl"
jq --slurpfile images "$work/images.jsonl" --slurpfile super "$seed/super-composition.json" \
    --argjson boot_avb "$boot_avb" --arg boot_source "$boot_source_sha" --arg rescue_source "$rescue_source_sha" \
    --arg empty_sha256 "$(hash "$work/super_empty.img")" --arg channel "$channel" --argjson encryption "$encryption" '
    . + {schema_version:1,artifact_kind:"uke-rawhide-super-fastboot",images:($images|from_entries),
         boot_sha256:($images|from_entries|.["boot.img"].sha256),boot_profile:"userdata-super",
         super_layout:$super[0].layout,
         targets:["super","userdata","dtbo_active","boot_active"],required_current_slot:null,
         super_empty_sha256:$empty_sha256,super_empty_role:"Metadata only, parsed by fastboot and never a flash task",
         installation:"fastboot update",installation_script:true,
         installer_modes:{fedora_only:true,android_fedora:false,stock_restore:false},
         installer_previews:{android_fedora:true,stock_restore:true},
         capacity_policy:"Grow to the measured physical userdata and super partitions during first boot",
         direct_fastboot_layout:"stock-gpt-only",direct_fastboot_exact_capacity_check:false,
         replaces_existing_userdata:true,rescue_boot_hardware_tested:false,
         xiaomi_pad_7_128gb_hardware_tested:false,xiaomi_pad_7_256gb_hardware_tested:false} |
    if $channel=="dev" then . + {root_encryption:$encryption} else . end |
    if $channel=="dev" and .desktop=="gnome" then
        . + {keyboard_package:"uke-gnome-keyboard-rs-1.2.0-1.fc46.aarch64",keyboard_extension:"uke-keyboard@senemos.org"} else . end |
    if $boot_avb then . + {boot_avb:{partition_name:"boot",partition_size:100663296,algorithm:"SHA256_RSA4096",
        signing_key:"AOSP RSA4096 test key",rollback_index:0,requires_unlocked_bootloader:true,
        source_sha256:{"boot.img":$boot_source,"rescue-boot.img":$rescue_source}}} else . end
' "$desktop_manifest" > "$work/manifest.json"
cp "$profile/"{android-info,fastboot-info}.txt "$work/"
if [[ $both_slots == true ]]; then
    cp "$profile/fastboot-info-both-slots.txt.in" "$work/fastboot-info.txt"
    jq '.targets=["super","userdata","dtbo_a","dtbo_b","boot_a","boot_b"]' "$work/manifest.json" > "$work/manifest.next.json"
    mv "$work/manifest.next.json" "$work/manifest.json"
fi
installer_files=(install.sh install.ps1 android-backup-manifest.sh)
backup_verifier_sha=$(hash "$profile/android-backup-manifest.sh")
for file in install.sh install.ps1; do
    grep -Fq "$backup_verifier_sha" "$profile/$file"
done
for file in "${installer_files[@]}"; do
    install -m 0644 "$profile/$file" "$work/$file"
done
if [[ $shared_input == true ]]; then
    installer_files+=(shared-android-cohort.json)
    for script in install-shared-fastboot.ps1 capture-gpt.ps1 apply-gpt.ps1 stage-shared-payloads.ps1 capture-android-slot.ps1 verify-bootchain.ps1; do
        install -m644 "$profile/$script" "$work/$script"
        installer_files+=("$script")
    done
    for script in install-shared-fastboot.sh provisioning-usb.sh check-shared-install.sh plan-host-gpt.sh make-boot-state-image.sh capture-gpt-serial.sh import-gpt-capture.sh prepare-fastboot-gpt.sh prepare-shared-payloads.sh stage-shared-payloads.sh apply-gpt-serial.sh capture-android-slot.sh verify-bootchain-serial.sh; do
        install -m755 "$repo/src/image/$script" "$work/$script"
        installer_files+=("$script")
    done
    jq --arg receipt_sha "$UKE_SHARED_FASTBOOT_RECEIPT_SHA256" '
        . + {shared_install_assets:{receipt:"shared-android-cohort.json",receipt_sha256:$receipt_sha,
             boot:"shared-boot.img",vbmeta:"shared-vbmeta.img",vbmeta_system:"shared-vbmeta_system.img",
             fedora_root:"userdata.img"}}
    ' "$work/manifest.json" > "$work/manifest.next.json"
    mv "$work/manifest.next.json" "$work/manifest.json"
fi
if [[ $shared_input == true && -n ${UKE_HOST_GPT_CLIENTS:-} ]]; then
    clients=$UKE_HOST_GPT_CLIENTS/host-gpt-clients.json
    jq -e '
        type=="object" and length>0 and all(keys[]; IN("x86_64","aarch64")) and
        all(to_entries[]; .key as $arch | (.value.member==("uke-recoveryctl-linux-"+$arch) and
            (.value.sha256|test("^[a-f0-9]{64}$")) and (.value.bytes|type=="number" and .==floor and .>0 and .<=33554432)))
    ' "$clients" >/dev/null
    while IFS=$'\t' read -r arch member sha bytes; do
        file=$UKE_HOST_GPT_CLIENTS/$member
        license=uke-host-gpt-$arch-LICENSES.txt
        [[ -f $file && ! -L $file && $(stat -c %s -- "$file") == "$bytes" && $(hash "$file") == "$sha" ]]
        install -m0755 "$file" "$work/$member"
        install -m0644 "$UKE_HOST_GPT_CLIENTS/$license" "$work/$license"
        installer_files+=("$member" "$license")
    done < <(jq -er 'to_entries[] | [.key,.value.member,.value.sha256,.value.bytes] | @tsv' "$clients")
    jq --slurpfile clients "$clients" '.host_gpt_clients=$clients[0]' "$work/manifest.json" > "$work/manifest.next.json"
    mv "$work/manifest.next.json" "$work/manifest.json"
fi
if [[ $shared_input == true ]]; then
    installer_files+=(provision-capture.json provision-write.json)
    jq '
        (.shared_install_assets |= . + {provisioning:{
            capture:{boot:"provision-capture.img",receipt:"provision-capture.json"},
            write:{boot:"provision-write.img",receipt:"provision-write.json"}}}) |
        .installer_modes.android_fedora = true |
        .installer_modes.stock_restore = true
    ' "$work/manifest.json" > "$work/manifest.next.json"
    mv "$work/manifest.next.json" "$work/manifest.json"
fi
# shellcheck disable=SC2119
archive=$(image_archive_name)
cat > "$work/README.txt" <<TEXT
Fedora Rawhide / $desktop_name / EXT4
Kernel $release (COPR ${channel} RPM $evr)

Direct installation replaces Android super and userdata. Back up all data and
keep the matching Xiaomi stock firmware package before installing. An unlocked
Uke with working, compatible vendor_boot and bootloader firmware is required.

This archive needs at least $super_size in super.

TEXT
if [[ $both_slots == true ]]; then
    sed "s|  fastboot update ./ARCHIVE_NAME|  fastboot --skip-reboot update ./$archive \&\&\n  fastboot set_active b \&\&\n  fastboot set_active a \&\&\n  fastboot reboot|" "$profile/direct-install.txt.in" >> "$work/README.txt"
else
    sed "s/ARCHIVE_NAME/$archive/g" "$profile/direct-install.txt.in" >> "$work/README.txt"
fi
cat >> "$work/README.txt" <<TEXT

In the default Android + Fedora layout, choose only the size of the Linux root.
The layout reserves 4 MiB for uke_boot_state automatically. Fedora keeps /boot
in its Linux root and uses a swap file. A separate /boot, ESP, swap or Fedora
rescue partition is optional.

When connected through ADB, the installer can copy selected shared folders and
verify the copy against the device's file names and SHA-256 hashes. Keep the
private verification records with the backup.

An optional .sig notice or a sparse AVB footer warning may appear in stock
Fastboot. Check the Sending, Writing and Rebooting results for installation
status. super_empty.img contains only the matching liblp layout for Fastboot
to read. super.img contains the payload sent to the physical super partition.

$(if [[ $both_slots == true ]]; then
    printf '%s\n' "This fresh Fedora-only installation writes super, userdata, and both slots' DTBO and boot." \
        "It preserves partition sizes, vendor_boot, vbmeta, and the device firmware."
else
    printf '%s\n' "Direct fastboot update writes super, userdata, and the active slot's DTBO and boot." \
        "It preserves partition sizes, the other slot's boot and DTBO, vendor_boot," \
        "vbmeta, and the device firmware."
fi)

On first boot Fedora grows EXT4 to the detected userdata size.
$super_roles
Xiaomi Pad 7 physical boot still needs testing.
The live rescue root is in super. Extract rescue-boot.img separately for a
temporary boot on a bootloader that supports fastboot boot, after ordinary
Fedora setup has created the administrator.

  unzip -j $archive rescue-boot.img
  fastboot boot rescue-boot.img

HyperOS OS3.0.304.0.WOZMIXM on a reported Xiaomi Pad 7 rejected RAM boot even
with the stock Android boot image. Keep matching stock firmware for recovery
on devices that reject this command.

Live rescue USB login uses the administrator password and first mounts
userdata read-only. Temporary rescue boot and login still need hardware testing.
TEXT
if [[ $channel == dev ]]; then
    cat >> "$work/README.txt" <<'TEXT'

Root encryption

The installed ext4 root starts unencrypted. Back up your data first.
Both slots must have compatible bootable kernels. Use external
power and keep it connected through the restart. Plasma Setup shows the
required charge for the installed kernel. Other conversion paths require 80%.

The tablet uses a hardware key to unlock at startup. Save the recovery
password. Plasma Setup asks for a separate recovery password if the
account password is too short. The unlocked bootloader limits protection against
another operating system running on this tablet.
TEXT
    if [[ $desktop_profile == plasma-mobile ]]; then
        echo "Mobile test build with a preset local administrator. Change the password after signing in. Disk encryption is available in Uke Control (Qt)." >> "$work/README.txt"
    elif [[ $enrollment == true ]]; then
        echo 'Choose encryption in Plasma Setup or open Storage in Uke Control (Qt) later.' >> "$work/README.txt"
    else
        echo 'In Uke Control (GTK), select Status > Encrypt Linux disk and confirm with your account password.' >> "$work/README.txt"
    fi
fi
if [[ $boot_avb == true ]]; then
    cat >> "$work/README.txt" <<'TEXT'

Both boot images include AVB metadata for firmware that chains the boot
partition from stock vbmeta. The public AOSP test key requires an unlocked
bootloader. Keep the bootloader unlocked. Automatic kernel slot staging
requires an updater that supports these AVB-wrapped boot images.
TEXT
fi
if [[ $shared_input == true ]]; then
    cat >> "$work/README.txt" <<'TEXT'

This archive carries the separate shared Senemos boot and AVB images for
Android + Fedora. The shared Android receipt identifies the Android system
images that must already be installed. Extract the scripts and choose
Android + Fedora in install.sh or install.ps1. The PC setup uses the host
uke-recoveryctl tool and the included boot-state image generator. The
installer selects the bundled PC tool when the ZIP supplies one for the
host architecture. Windows uses WSL for GPT planning and native Fastboot
and serial for tablet operations.
The Fastboot update flash list still selects Fedora only.
TEXT
else
    cat >> "$work/README.txt" <<'TEXT'

The PC installer can preview Android + Fedora and stock restoration requests
with this archive. Applying either request requires an archive with the
matching shared Android boot and provisioning images.
TEXT
fi
if [[ $shared_input == true ]]; then
    cat >> "$work/README.txt" <<'TEXT'

The PC installer can use provision-capture.img to read the device layout
and provision-write.img to apply the reviewed layout. Their boot and
verification files are included with the shared installation assets.
On Linux use install.sh --boot-profile capture ZIP RELEASE_SHA256.
On Windows use install.ps1 -Archive ZIP -ReleaseSha256 RELEASE_SHA256
-BootProfile capture. Use the write profile when the GPT transaction is ready.
TEXT
fi
(
    cd "$work"
    sha256sum android-info.txt fastboot-info.txt manifest.json README.txt super_empty.img "${files[@]}" "${installer_files[@]}" > SHA256SUMS
    zip -q -1 "$output/$archive" android-info.txt fastboot-info.txt manifest.json README.txt SHA256SUMS super_empty.img "${files[@]}" "${installer_files[@]}"
)
unzip -tq "$output/$archive"
for file in android-info.txt fastboot-info.txt; do
    unzip -p "$output/$archive" "$file" | cmp - "$profile/$file"
done
printf '%s\n' android-info.txt fastboot-info.txt manifest.json README.txt SHA256SUMS super_empty.img "${files[@]}" "${installer_files[@]}" |
    LC_ALL=C sort > "$work/expected-entries"
unzip -Z -1 "$output/$archive" | LC_ALL=C sort | cmp - "$work/expected-entries"
if [[ $readback_gms == true ]]; then
    bash "$repo/src/image/verify-shared-fastboot-zip.sh" "$output/$archive" "$work/vmlinuz" \
        "$boots/shared-kernel-manifest.json" "$UKE_SHARED_FASTBOOT_RECEIPT_SHA256" \
        "$(jq -er .root_sparse_sha256 "$desktop_manifest")" "$(stat -Lc %s "$work/userdata.img")"
fi
cp "$work/"{manifest.json,README.txt} "$output/"
(cd "$output"; sha256sum "$archive" README.txt manifest.json > SHA256SUMS)

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Offline readback. No mounts, device I/O, credentials or vendor execution.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 4 || $# == 5 ]] || {
    echo "Usage: ${0##*/} STOCK_TREE QTEE_RPM TRUST_DB LOGICAL_OUTPUT [SIGNED_CORE_RPM]" >&2
    exit 64
}
here=$(cd -- "$(dirname -- "$0")/../src/device/axionos" && pwd)
profile=$here/uke-2.9-20261208-gms
input=$(realpath -e -- "$1")
rpm=$(realpath -e -- "$2")
trust=$(realpath -e -- "$3")
images=$(realpath -e -- "$4")
core=
if (( $# == 5 )); then core=$(realpath -e -- "$5"); fi
tmp=$(mktemp -d)
trap 'find "$tmp" -depth -delete' EXIT
cd "$tmp"
hash() { sha256sum < "$1" | cut -d ' ' -f1; }
refuse() {
    if bash "$@" > negative.log 2>&1 || [[ -e rejected || -L rejected ]]; then
        echo "Unexpected admission by ${1##*/}" >&2
        exit 1
    fi
}
bash "$here/stage-uke-gms-services.sh" "$input" services
bash "$here/stage-uke-qtee-transport.sh" --gms "$input/vendor" "$rpm" "$trust" transport
bash "$here/stage-uke-qtee-policy.sh" --gms "$input" policy
stages=(services policy transport)
gate=null
if [[ -n $core ]]; then
    bash "$here/stage-uke-boot-modules.sh" --gms "$input/vendor" "$core" "$trust" modules
    gate=$(jq -ec . modules/boot-modules.json)
    stages+=(modules)
fi
for stage in "${stages[@]}"; do
    if [[ $stage != modules ]]; then (cd "$stage"; sha256sum -c --strict --quiet SHA256SUMS); fi
    dirs=("$stage/vendor")
    if [[ $stage == policy ]]; then dirs+=("$stage/odm"); fi
    find "${dirs[@]}" -type f -print0 > files
    [[ -s files ]]
    while IFS= read -r -d '' file; do
        path=${file#*/}
        debugfs -R "dump /${path#*/} readback" "$images/${path%%/*}.img" 2>>readback.log
        cmp -- "$file" readback
        unlink readback
    done < files
done
for name in security.keymint gatekeeper; do
    rc=transport/vendor/etc/init/android.hardware.$name-service-qti.rc
    [[ $(grep -Fxc '    setenv UKE_QTEE_REQUIRE_LISTENERS 1' "$rc") == 1 ]]
done
[[ $(grep -Ec '^/dev/tee[0-9]+ 0660 root system$' policy/vendor/etc/ueventd.rc) == 16 ]]
debugfs -R 'dump /build.prop vendor.prop' "$images/vendor.img" 2>>readback.log
grep -Fxq ro.crypto.metadata_init_delete_all_keys.enabled=false vendor.prop
if grep -Fxq ro.crypto.metadata_init_delete_all_keys.enabled=true vendor.prop; then exit 1; fi
grep -Fxq persist.sys.fuse.passthrough.enable=true vendor.prop
grep -Fxq debug.hwui.use_hint_manager=true vendor.prop
jq -se --slurpfile stock "$profile/logical-images.json" --argjson gate "$gate" \
    --arg power "$(hash services/vendor/etc/powerhint.json)" --arg prop "$(hash vendor.prop)" \
    --arg rpm "$(hash "$rpm")" --arg vendor "$(hash "$images/vendor.img")" --arg odm "$(hash "$images/odm.img")" '
    length==1 and (.[0] | .profile_id==$stock[0].profile_id and .fastboot_sha256==$stock[0].fastboot_sha256 and
    .stock_images==$stock[0].stock_images and .transport_rpm_sha256==$rpm and
    .images["vendor.img"].sha256==$vendor and .images["odm.img"].sha256==$odm and
    .boot_module_gate_staged==($gate!=null) and .boot_modules==$gate and
    .services.powerhint_sha256==$power and .services.uffd_gc==true and
    .services.fuse_passthrough_requested==true and .services.usb_midi_function=="midi.gs5" and
    .qtee.requires_listeners==true and .persist_mount.readonly==true and
    .metadata_key_init.vendor_build_prop_sha256==$prop and .metadata_key_init.delete_all_keys==false)
' "$images/logical-images.json" >/dev/null
mkdir empty
refuse "$here/stage-uke-qtee-transport.sh" --gms "$input/vendor" "$rpm" "$tmp/empty" rejected
head -c 256 "$rpm" > truncated
refuse "$here/stage-uke-qtee-transport.sh" --gms "$input/vendor" truncated "$trust" rejected
# Copy only checked paths, never a complete partition.
{
    awk '{print $2}' "$profile/services.sha256"
    jq -r '.stock_files|keys[]' "$profile/qtee-policy-lock.json"
    jq -r '(.vendor_files|keys[]|"vendor/"+.),(.listener_files|keys[]|"vendor/lib64/"+.)' "$profile/qtee-lock.json"
} | sort -u > paths
while read -r path; do install -Dm600 "$input/$path" "alt/$path"; done < paths
printf x >> alt/vendor/etc/powerhint.json
refuse "$here/stage-uke-gms-services.sh" alt rejected
printf x >> alt/vendor/lib64/libqtikeymint.so
refuse "$here/stage-uke-qtee-transport.sh" --gms alt/vendor "$rpm" "$trust" rejected
printf x >> alt/vendor/etc/selinux/vendor_sepolicy.cil
refuse "$here/stage-uke-qtee-policy.sh" --gms alt rejected
refuse "$here/stage-uke-qtee-policy.sh" "$input" rejected
echo 'Verified GMS service files, image digests, key preservation and six rejection controls.'

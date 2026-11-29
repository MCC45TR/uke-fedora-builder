#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS AOSP graphics: %s\n' "$*" >&2; exit 1; }

[[ $# == 2 && -d $1 && ! -e $2 && ! -L $2 ]] ||
    fail "usage: ${0##*/} AOSP_CHECKOUT NEW_AOSP_VENDOR"
source_root=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
scripts=$(dirname -- "$(realpath -e -- "$0")")
[[ $output != "$source_root" && $output != "$source_root"/* ]] || fail 'place the export outside the AOSP checkout'

# The allocator and Composer import frozen interfaces from the same release.
pinned_projects=(
    .repo/manifests:8197453b33b14e8e14c0c2b3329934ed7a4a6b36
    build/make:5ce6f787337d0223710bf7d4a16dbe6d2a35f777
    build/soong:6722dd8833db7482df1a2543ca3fcf67ddf0f7b1
    build/release:c85f4aebe46714235599a9bd6430a0fe30c6e8d5
    external/drm_hwcomposer:87daba89b05fabc7f1e9316e3f283f19fd0c45cd
    external/minigbm:ce79bbee67b3e2ea7abb110e1415e9ceceaa6471
    hardware/interfaces:0162af698935100a590b7359581ac8b1b80693e5
    frameworks/native:ae266dcb706d083868578cfedce381ef44488a07
    system/tools/aidl:9a94664f74536bf28010207fd1804b04c6435e2c
)
for source in "${pinned_projects[@]}"; do
    project=${source%:*}
    revision=${source##*:}
    git_dir=$source_root/$project
    [[ -d $git_dir && $(git -C "$git_dir" rev-parse --verify HEAD) == "$revision" ]] ||
        fail "sync $project to AOSP android-vts-17.0_r1"
    [[ -z $(git -C "$git_dir" status --porcelain --untracked-files=no) ]] ||
        fail "restore the tracked source files in $project before building"
done

jobs=${GBOS_AOSP_JOBS:-4}
[[ $jobs =~ ^[1-9][0-9]*$ ]] || fail 'GBOS_AOSP_JOBS must be a positive integer'
export OUT_DIR=$source_root/out/uke_gbos_graphics
product=$source_root/device/uke/gbos_graphics
mkdir -p -- "${product%/*}"
mkdir -- "$product" || fail 'the Uke graphics product directory is already occupied'
work=
cleanup() {
    rm -f -- "$product/AndroidProducts.mk" "$product/uke_gbos_graphics.mk" "$product/googlebookos-msm-graphics.mk"
    rmdir -- "$product" 2>/dev/null || true
    if [[ -n $work ]]; then find "$work" -depth -delete; fi
}
trap cleanup EXIT
install -m644 -- "$scripts/aosp/AndroidProducts.mk" "$scripts/aosp/uke_gbos_graphics.mk" \
    "$scripts/../../googlebookos-msm-graphics.mk" "$product/"

composer=android.hardware.composer.hwc3-service.drm
allocator=android.hardware.graphics.allocator-service.minigbm
allocator_interface=android.hardware.graphics.allocator-V3-ndk
modules=("$composer" "$allocator" "$allocator_interface" drm_hwcomposer_atom_reporter
    libminigbm_gralloc libminigbm_gralloc4_utils mapper.minigbm gralloc.minigbm)
work=$(mktemp -d -- "${output%/*}/.gbos-aosp-graphics.XXXXXXXX")
(
    cd -- "$source_root"
    # AOSP's setup functions expect unset variables and unguarded probes.
    set +eu
    source build/envsetup.sh &&
        lunch uke_gbos_graphics aosp_current userdebug &&
        m "-j$jobs" "${modules[@]}" &&
        [[ -d $ANDROID_PRODUCT_OUT/vendor ]] &&
        realpath -e -- "$ANDROID_PRODUCT_OUT/vendor" > "$work/vendor.path"
) || fail 'AOSP failed to build the Uke graphics modules'

vendor=$(<"$work/vendor.path")
artifacts=("bin/hw/$composer" "bin/hw/$allocator" "lib64/$allocator_interface.so"
    lib64/drm_hwcomposer_atom_reporter.so lib64/libminigbm_gralloc.so
    lib64/libminigbm_gralloc4_utils.so lib64/hw/mapper.minigbm.so lib64/hw/gralloc.minigbm.so)
mkdir -p -- "$work/vendor/"{bin/hw,lib64/hw}
for path in "${artifacts[@]}"; do
    [[ -s $vendor/$path && ! -L $vendor/$path ]] || fail "AOSP output is missing $path"
    mode=644
    [[ $path != bin/* ]] || mode=755
    install -m "$mode" -- "$vendor/$path" "$work/vendor/$path"
done
(cd -- "$work/vendor" && sha256sum -- "${artifacts[@]}" > SHA256SUMS)
printf '%s\n' "${pinned_projects[@]}" > "$work/vendor/AOSP-REVISIONS.txt"
mv -nT -- "$work/vendor" "$output"
[[ ! -d $work/vendor ]] || fail 'output appeared during export'

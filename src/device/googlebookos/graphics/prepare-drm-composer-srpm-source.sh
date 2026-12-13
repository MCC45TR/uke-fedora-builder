#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS DRM Composer sources: %s\n' "$*" >&2; exit 1; }

name=uke-gbos-drm-composer-android-17.0.0
[[ $# == 1 && ${1##*/} == "$name.tar.gz" && ! -e $1 && ! -L $1 ]] ||
    fail "usage: ${0##*/} NEW_PATH/$name.tar.gz"
output=$(realpath -m -- "$1")
work=$(mktemp -d -- "${output%/*}/.gbos-drm-composer-source.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
root=$work/$name
mkdir -p -- "$root/inputs/target"
source "$(dirname -- "$(realpath -e -- "$0")")/graphics-source-bundle.sh"

gitiles=https://android.googlesource.com/platform
interfaces=$gitiles/hardware/interfaces/+archive/0162af698935100a590b7359581ac8b1b80693e5
framework=$gitiles/frameworks/native/+archive/ae266dcb706d083868578cfedce381ef44488a07
vndk=$gitiles/prebuilts/vndk/v34/+/c6a2527f4e03a89896f9d44331bc6fe91f679aab/arm64/arch-arm64-armv8-a/shared

fetch_graphics_source inputs/drm_hwcomposer.tar.gz 956f21c00d147a5983121462786229940afbe5160a49cd03a8818832f9154a09 gitiles-tar \
    "$gitiles/external/drm_hwcomposer/+archive/87daba89b05fabc7f1e9316e3f283f19fd0c45cd.tar.gz"
fetch_graphics_source inputs/composer5.tar.gz 51807778fa2f4373c13753a272d407c270cc0edfc827c2c5c8e56b08262e99e3 gitiles-tar \
    "$interfaces/graphics/composer/aidl/aidl_api/android.hardware.graphics.composer3/5.tar.gz"
fetch_graphics_source inputs/drm1.tar.gz c8eb93776306b4fa94a0673ea548cb7e376b537fb611555f650ee8adce6d683d gitiles-tar \
    "$interfaces/drm/common/aidl/aidl_api/android.hardware.drm.common/1.tar.gz"
fetch_graphics_source inputs/libdisplay-info.tar.gz 2f25ec98388b8342a883b79e0f05e95e583218cbbc23ad772a51779e7e918595 gitiles-tar \
    "$gitiles/external/libdisplay-info/+archive/ece44313d723c11983e8d2fb01411eb11e717e3f.tar.gz"
fetch_graphics_source inputs/math.tar.gz 9056adbf0fcec5ce5cd0cfac8b7e4e18dedc9c7ec17bdcbde53a48a774c4346f gitiles-tar \
    "$framework/libs/math.tar.gz"
fetch_graphics_source inputs/ui.tar.gz d6cc56ac47e297a53938f00c869c1d26511d209cd0388ea818de24b1f5eb0f5f gitiles-tar \
    "$framework/libs/ui/include.tar.gz"
fetch_graphics_source inputs/ui-types.tar.gz 678148041de6e4d74d71d8d2ae35490b7d28e6973e9ca186da4c6359ebfe3dd6 gitiles-tar \
    "$framework/libs/ui/include_types.tar.gz"
fetch_graphics_source inputs/ui-vndk.tar.gz 3df434190bf2bd7e888152b936caf9a3edc7aec05bc83f0ea907b8ded762980a gitiles-tar \
    "$framework/libs/ui/include_vndk.tar.gz"
fetch_graphics_source inputs/target/libhardware.so 0c9ba62f4f836b821491531ba3c12b68e6b21747d9015a38dd8924f2766c1101 base64 \
    "$vndk/vndk-sp/libhardware.so?format=TEXT"
fetch_graphics_source inputs/target/libui.so 60f82af247d3b081c0435b40bd95f19a35183bb0c08b7a313b681f47502440d4 base64 \
    "$vndk/vndk-core/libui.so?format=TEXT"

write_graphics_source_bundle

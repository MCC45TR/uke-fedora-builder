#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare the optional native graphics producer's original Axion product.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'AxionOS graphics source: %s\n' "$*" >&2; exit 1; }
[[ $# == 3 && -d $1 && -d $2 && ! -e $3 && ! -L $3 ]] ||
    fail 'expected AXION_BUILD_MAKE AXION_DRM_HWCOMPOSER NEW_OUTPUT'
source=$(realpath -e -- "$1")
composer=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
[[ -d ${output%/*} && $output != "$source" && $output != "$source/"* &&
   $output != "$composer" && $output != "$composer/"* ]] || fail 'output must be outside both source trees'
here=$(dirname -- "$(realpath -e -- "$0")")
profile=$here/uke-2.9-20261123
product=target/product/aosp_arm64.mk
revision=d13e16f376c4220624830d9e4411bb36057efb27
stock_sha=1ff2a8df492a8806a773b2ffc307a2d2ace3f18105070527db0b09717b6ad073
[[ $(git -C "$source" rev-parse --show-toplevel) == "$source" &&
   $(git -C "$source" rev-parse --verify 'HEAD^{commit}') == "$revision" ]] || fail 'unexpected Axion build/make revision'
[[ -f $source/$product && $(realpath -e -- "$source/$product") == "$source/$product" ]] ||
    fail 'missing or redirected aosp_arm64 product'
printf '%s  %s\n' "$stock_sha" "$source/$product" | sha256sum --check --strict --quiet ||
    fail 'unexpected aosp_arm64 product source'
composer_file=drm/ResourceManager.cpp
[[ $(git -C "$composer" rev-parse --show-toplevel) == "$composer" &&
   $(git -C "$composer" rev-parse --verify 'HEAD^{commit}') == 423951fda2f3d74538b1db5c56f321178ac4c053 ]] ||
    fail 'unexpected Axion drm_hwcomposer revision'
[[ -f $composer/$composer_file && $(realpath -e -- "$composer/$composer_file") == "$composer/$composer_file" ]] ||
    fail 'missing or redirected drm_hwcomposer source'
IFS=$'\t' read -r composer_before_sha composer_after_sha < "$profile/drm-primary-minor-gaps.tsv"
printf '%s  %s\n' "$composer_before_sha" "$composer/$composer_file" | sha256sum --check --strict --quiet ||
    fail 'unexpected drm_hwcomposer source'

work=$(mktemp -d -- "${output%/*}/.axion-graphics-product.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/result"
install -m644 -- "$source/$product" "$work/result/aosp_arm64.mk"
install -m644 -- "$composer/$composer_file" "$work/result/ResourceManager.cpp"
git -C "$work/result" apply --no-index -- "$profile/drm-primary-minor-gaps.patch"
printf '%s  %s\n' "$composer_after_sha" "$work/result/ResourceManager.cpp" | sha256sum --check --strict --quiet
cat >> "$work/result/aosp_arm64.mk" <<'MAKE'

# Native Uke graphics producer.
$(call soong_config_set,minigbm,platform,msm)
PRODUCT_PACKAGES += \
    android.hardware.composer.hwc3-service.drm \
    android.hardware.graphics.allocator-service.minigbm \
    drm_hwcomposer_atom_reporter \
    libminigbm_gralloc \
    libminigbm_gralloc4_utils \
    mapper.minigbm \
    gralloc.minigbm
MAKE
(cd -- "$work/result"; sha256sum aosp_arm64.mk ResourceManager.cpp > SHA256SUMS)
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -d $work/result ]]

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare the optional native graphics producer's original Axion product.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'AxionOS graphics source: %s\n' "$*" >&2; exit 1; }
[[ $# == 2 && -d $1 && ! -e $2 && ! -L $2 ]] ||
    fail 'expected AXION_BUILD_MAKE NEW_OUTPUT'
source=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
[[ -d ${output%/*} && $output != "$source" && $output != "$source/"* ]] || fail 'output must be outside build/make'
product=target/product/aosp_arm64.mk
revision=d13e16f376c4220624830d9e4411bb36057efb27
stock_sha=1ff2a8df492a8806a773b2ffc307a2d2ace3f18105070527db0b09717b6ad073
[[ $(git -C "$source" rev-parse --show-toplevel) == "$source" &&
   $(git -C "$source" rev-parse --verify 'HEAD^{commit}') == "$revision" ]] || fail 'unexpected Axion build/make revision'
[[ -f $source/$product && $(realpath -e -- "$source/$product") == "$source/$product" ]] ||
    fail 'missing or redirected aosp_arm64 product'
printf '%s  %s\n' "$stock_sha" "$source/$product" | sha256sum --check --strict --quiet ||
    fail 'unexpected aosp_arm64 product source'

work=$(mktemp -d -- "${output%/*}/.axion-graphics-product.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/result"
install -m644 -- "$source/$product" "$work/result/aosp_arm64.mk"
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
(cd -- "$work/result"; sha256sum aosp_arm64.mk > SHA256SUMS)
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -d $work/result ]]

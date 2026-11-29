# SPDX-License-Identifier: Apache-2.0

$(call inherit-product, $(SRC_TARGET_DIR)/product/aosp_arm64.mk)
$(call inherit-product, device/uke/gbos_graphics/googlebookos-msm-graphics.mk)

PRODUCT_NAME := uke_gbos_graphics
PRODUCT_MODEL := Uke GooglebookOS graphics build

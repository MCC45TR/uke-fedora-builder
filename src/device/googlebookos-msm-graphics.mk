# SPDX-License-Identifier: Apache-2.0

# Select the native DRM backend and the MSM minigbm allocator for Uke.
$(call soong_config_set,DRMHWC,backend,)
$(call soong_config_set,DRMHWC,atom_reporter,)
$(call soong_config_set,minigbm,platform,msm)

PRODUCT_VENDOR_PROPERTIES += ro.hardware.gralloc=minigbm

PRODUCT_PACKAGES += \
    android.hardware.composer.hwc3-service.drm \
    android.hardware.graphics.allocator-service.minigbm \
    gralloc.minigbm \
    mapper.minigbm

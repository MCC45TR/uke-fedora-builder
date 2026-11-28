# Prepare the Uke GooglebookOS boot cohort

The Senemos GooglebookOS profile supplies the kernel, Uke DTB and signed
modules. Build the boot, init_boot and vendor_boot images through that
profile's boot composer and include the fitted Uke DTBO as `dtbo.img`.
Supply the six raw, AVB-footed EROFS images as `system.img`, `vendor.img`,
`product.img`, `system_ext.img`, `system_dlkm.img` and `vendor_dlkm.img`.
The DLKM images need modules built and signed by the selected kernel build.

## Uke graphics providers

Inherit `src/device/googlebookos-msm-graphics.mk` from the Uke Android
vendor product after shared graphics defaults. Use `external/drm_hwcomposer`
and `external/minigbm` from the AOSP `android-vts-17.0_r1` source baseline.
The fragment selects DRM Composer3 AIDL 5, MSM minigbm allocator AIDL 3
and its stable mapper 5. The Uke vendor product must replace the Mica
allocator service and its manifest fragment when it uses this selection.
Keep one provider for each `default` Binder instance.

Pair this selection with a Turnip build for Uke's Adreno GPU. Verify the
vendor file contexts, effective VINTF manifest, shared-library dependencies,
Binder service registration and access to the fitted MSM DRM devices.
Exercise frame presentation with linear DMA-BUF allocations and fences
before adding format modifiers. The package selection is a source input
for building `vendor.img`. Its runtime acceptance requires a Uke graphics
test with SurfaceFlinger and an actual display.

[AOSP DRM Composer3](https://android.googlesource.com/platform/external/drm_hwcomposer/+/refs/tags/android-vts-17.0_r1/Android.bp)
[AOSP MSM minigbm](https://android.googlesource.com/platform/external/minigbm/+/refs/tags/android-vts-17.0_r1/Android.bp)

## Assemble the boot cohort

The geometry JSON contains `product: "uke"` and a `partitions` object.
Record bytes for `super` and both slots of `boot`, `init_boot`,
`vendor_boot`, `dtbo` and `vbmeta` from the target geometry. Supply the
required snapshot reserve in bytes as a 4 KiB multiple.

Use the host's AOSP partition and AVB tools `lpmake`, `lpdump`,
`lpunpack`, `simg2img` and `avbtool`, along with Bash and jq. The
Fastboot parser test uses the host Fastboot client and a loopback peer.

```sh
bash src/image/build-googlebookos-super.sh "$geometry" "$logical" "$reserve" "$super_output"
bash src/image/build-googlebookos-vbmeta.sh "$geometry" "$boot" "$logical" \
  "$signing_key" "$rollback_index" "$avb_output"
bash src/image/googlebookos-fastboot-plan.sh "$geometry" "$plan_output"
```

The super builder verifies each hashtree, reads all three liblp metadata
slots and compares both sets of unpacked logical images against the
inputs. The AVB builder signs four physical hash descriptors and six
logical hashtree descriptors with the supplied RSA-4096 key. Keep the
private key outside the output. The plan records the exact destination
sizes, the snapshot-state requirement and the physical write order used
by `fastboot update`.

The resulting super image occupies the shared `super` partition. A device
currently using it for Fedora swap and recovery needs an independently
verified storage migration and recovery path. The plan covers the boot
cohort and super payload. Userdata and metadata provisioning depend on
the installation and encryption policy for the target device.

[Android dynamic partition layout](https://source.android.com/docs/core/ota/dynamic_partitions/implement)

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
and its stable mapper 5. It also selects the legacy `gralloc.minigbm`
module. The Mesa Android NDK path uses this module to get format,
DMA-BUF plane, stride, offset and modifier metadata from the same MSM
minigbm buffer implementation. Build Turnip with the MSM DRM kernel backend.

To produce the Android graphics inputs, use a host build workspace
synced to the AOSP manifest tag `android-vts-17.0_r1`. Keep a separate
workspace with storage for the Android source and build output. The host
command registers the `uke_gbos_graphics-aosp_current-userdebug` product,
compiles the named vendor modules using Soong and exports the eight
graphics files with their checksums. It uses the generic ARM64 product
for the build and keeps its output under `out/uke_gbos_graphics`.

```sh
bash src/device/googlebookos/graphics/build-aosp-graphics.sh \
  "$aosp_checkout" "$aosp_graphics_vendor"
```

The allocator AIDL v3 shared library also has a standalone build for
vendor linker qualification. Prepare its pinned public source archive
with `prepare-allocator-aidl-srpm-source.sh` from the graphics directory.
Build `packaging/uke-gbos-allocator-aidl-android.spec` with that archive
and `build-allocator-aidl-android.sh` in Rawhide x86_64 COPR. The resulting
RPM carries `android.hardware.graphics.allocator-V3-ndk.so`, the frozen
interface hash, and the exact dynamic dependencies. Qualify those
dependencies against the fitted system and vendor linker namespaces.
The allocator service, Mapper and Composer come from the Soong product.

The MSM buffer library and legacy gralloc module can also be built on
the Rawhide x86_64 COPR worker. Prepare the public sources using
`prepare-minigbm-srpm-source.sh`, then build
`packaging/uke-gbos-minigbm-android.spec` with this archive, the allocator
platform source archive and `build-minigbm-android.sh`. The worker builds
the native MSM configuration of `lib64/libminigbm_gralloc.so` and
`lib64/hw/gralloc.minigbm.so`. It records their checksums and Android
dependencies for vendor linker qualification. The target uses Mica's
actual libdrm, DMA-BUF heap provider and sync library.

For the matching allocator service, Mapper 5 and Gralloc4 utility
library, prepare the source archive with
`prepare-minigbm-hal-srpm-source.sh` and build
`packaging/uke-gbos-minigbm-hal-android.spec`. Supply the allocator and
minigbm source archives plus the pinned signed host RPMs from those
two builds. The allocator service links to the separately installed
utility library. Mapper 5 includes the same utility source in its own
library for loading into the graphics client's process.

For Composer, prepare the public release inputs with
`prepare-drm-composer-srpm-source.sh` and build
`packaging/uke-gbos-drm-composer-android.spec` in Rawhide x86_64 COPR.
Supply the pinned allocator AIDL, minigbm and minigbm HAL source
archives. This produces the native Composer 3 service and the default
atom reporter. The worker uses the upstream host-only libdisplay-info
generator for its PNP ID table. The fitted Android image supplies
Composer 5 AIDL, libui and libdrm at runtime.

Build `packaging/uke-gbos-turnip-android.spec` in the Rawhide x86_64
host-tools chroot. The source RPM takes the pinned Mesa, libdrm and zlib
archives, the pinned zlib Meson wrap and `build-turnip-android.sh`. The
worker uses the verified NDK r30 archive from the Android download server.
The linked driver uses static libdrm, zlib and C++ runtime libraries for
the Android Vulkan namespace. The RPM carries the AArch64 Vulkan HAL,
its digest and its dynamic dependencies for the image builder. The Mesa
Python generators run on the build host.

Pass the fitted vendor tree, the exported AOSP vendor files and the
Android Turnip HAL from the matching source build to the overlay stager.

```sh
bash src/device/googlebookos/graphics/stage-msm-graphics.sh \
  "$fitted_mica_vendor" "$aosp_graphics_vendor" \
  "$turnip_android_hal" "$graphics_overlay"
```

The stager checks the AArch64 Bionic files and required Binder and mapper
interfaces. It updates the existing allocator and mapper declarations and
preserves the allocator restart signal used by Mica's media service. The
Vulkan driver is installed at the path selected by Mica's Vulkan property.
Verify the full APEX and vendor linker namespaces and Binder registrations
on the target image. The graphics overlay must precede `vendor.img` sealing.

Pair this selection with a Turnip build for Uke's Adreno GPU. Stage the
verified Uke `gen71100_gmu.bin`, `gen71100_sqe.fw` and `gen71100_zap.mbn`
using their basenames in the firmware manifest. The Senemos GooglebookOS
bootconfig sets `/vendor/firmware` as the kernel firmware search path.

```sh
bash src/device/googlebookos/graphics/stage-adreno732-firmware.sh \
  "$verified_uke_firmware" "$firmware_sha256" "$adreno_vendor_overlay"
```

Merge this overlay into the vendor image inputs. The fitted device tree
comes from the Uke ABL-selected vendor DTB and DTBO. The cumulative
Senemos kernel uses the ABL panel selector to prepare the native O82
and Adreno 732 providers. Verify the vendor file contexts, effective VINTF
manifest, shared-library dependencies, Binder service registration and
access to the fitted MSM DRM devices.
Exercise frame presentation with linear DMA-BUF allocations and fences
before adding format modifiers. The package selection is a source input
for building `vendor.img`. Its runtime acceptance requires a Uke graphics
test with SurfaceFlinger and an actual display.

[AOSP DRM Composer3](https://android.googlesource.com/platform/external/drm_hwcomposer/+/refs/tags/android-vts-17.0_r1/Android.bp)
[AOSP MSM minigbm](https://android.googlesource.com/platform/external/minigbm/+/refs/tags/android-vts-17.0_r1/Android.bp)
[Mesa Android build](https://docs.mesa3d.org/android.html)

## Stage the native QTEE client for KeyMint

Build `packaging/uke-gbos-qtee-android.spec` in AArch64 COPR. The build
uses AOSP Bionic headers, pinned Qualcomm MinkIPC and quic-teec source,
QCBOR, and exported symbol lists from the selected Android runtime. The
signed result carries `libukeqtee-client.so`, `libminkadaptor.so`,
`libqcomtee.so` and `uke-qtee-listenerd` under
`/usr/share/uke-gbos-qtee-android` with their hashes.
Include those three libraries and the stock `libminkdescriptor.so` in
the Uke vendor link namespace. Use the security libraries extracted
from the same verified Uke vendor cohort. The client uses the Android
service's credentials when registering with the fitted QTEE.

The source RPM archive contains the build script and an `inputs`
directory. Use the following layout for the pinned sources.

| Directory or file | Source |
| --- | --- |
| `bionic/include`, `bionic/private`, `bionic/crtbrand.S` | Bionic `libc/include`, `libc/private`, `libc/arch-common/bionic/crtbrand.S` |
| `bionic/crt/libc/arch-common/bionic` | Bionic `crtbegin.c`, `crtend.S`, `asm_multiarch.h`, `__dso_handle.h`, `atexit.h` and `pthread_atfork.h` with original paths below `libc` |
| `bionic/crt/libc/bionic/libc_init_common.h` | Bionic `libc/bionic/libc_init_common.h` |
| `bionic/android-uapi` | Bionic `libc/kernel/android/uapi` |
| `bionic/uapi` | Bionic `libc/kernel/uapi/linux` and `asm-generic`, with `asm-arm64/asm` at `uapi/asm` |
| `minkadaptor`, `qcomtee`, `qcbor` | Qualcomm MinkIPC `libminkadaptor`, Qualcomm quic-teec `libqcomtee`, QCBOR `inc` and `src` |
| `qtee-client.cpp` | This project's `src/device/googlebookos/keymint/qtee-client.cpp` |
| `qtee-endpoint.cpp`, `qtee-endpoint.patch`, `qtee-endpoint-test.cpp` | Project KeyMint endpoint source and patch, plus `tests/googlebookos-qtee-endpoint.cpp` |
| `qtee-listenerd.cpp`, `qtee-listenerd-test.cpp` | Project listener daemon and `tests/googlebookos-qtee-listenerd.cpp` |
| `qtee-listener-oem.c` | Project listener adapter for C providers without a prototype |

Write the upstream revisions to `inputs/sources.tsv` and include the
upstream license notices. Generate text export lists from `libc.so`,
`libm.so` and `libdl.so` in the verified runtime APEX and the vendor log
library from the selected Android image.

```sh
bash src/device/googlebookos/keymint/export-bionic-symbols.sh \
  "$bionic_lib64" inputs/bionic-exports "$vendor_lib64/liblog.so"
```

The exporter includes defined global or weak symbols with default
visibility, including the runtime's IFUNC exports. It retains the base
of unversioned and default-version names. The SRPM uses the text lists.
Keep the runtime binaries for local testing.

Generate `inputs/inputs.sha256` from every other regular file inside
`inputs` with relative paths. The COPR script verifies the manifest
before building. The comparison with the actual target runtime uses
the same Bionic APEX and the stock vendor cohort.

```sh
bash src/device/googlebookos/keymint/stage-qtee-client.sh \
  --with-keymaster-hidl "$stock_keymaster_hidl_4_1" "$verified_hidl_sha256" \
  "$stock_deviceutils" "$verified_deviceutils_sha256" "$android_qtee_client" "$keymint_output"
```

The staging command needs host binutils. It prepares the libraries
for `vendor/lib64`. Mica needs the verified Uke vendor copy of
`android.hardware.keymaster@4.1.so` in that directory for
`libqtikeymint.so`. The stager verifies its digest and ELF identity.
The staged stock consumer uses the native client
symbol for registration and keeps its original Mink retry provider. The
command verifies two equal-length strings in the ELF dynamic string table,
the stock hash, the symbol slots, the code, and the segment and note
layout. Qualify the Android linker namespace, SELinux device access,
KeyMint registration and encrypted data before selecting the staged pair
in a device image. QSEECom DMA-BUF transport has its own qualification.

When assembling `vendor.img`, preserve the base Android file metadata,
including numeric ownership, mode and extended attributes on parent
directories. Extract and rebuild EROFS in the same metadata-preserving
environment, for example using `fsck.erofs --xattrs --preserve` and
`mkfs.erofs` within a single `fakeroot` session. Label the new files
using the target platform and vendor file contexts. The platform's
`vendor_file` rule supplies the label for library paths without a
specific vendor rule. Treat an unresolved `<<none>>` lookup as an
image assembly failure. The stock
`keymint-service-qti` executable uses `vendor_hal_keymint_qti_exec`
in Mica's vendor policy. Retain the device VINTF fragment and service
definition from the verified Uke cohort. Check the resulting labels,
permissions, file contents and EROFS structure before adding the AVB
hashtree. Bind the resulting descriptor to the vbmeta for that image.

The mainline TEE ABI identifies QTEE through the TEE implementation ID
and object-reference capability. The native client in
`uke-gbos-qtee-android` 0.2.0 discovers the normal client node through
`/sys/class/tee` and verifies `TEE_IOC_VERSION` on the descriptor it
hands to the QTEE object adapter. The HAL requires read access to the
class identity and read/write access to that verified client node.
For the boot qualification, capture the generated Android linker
configuration, init's service launch, the SELinux domain, the
registered HAL and an encrypted data reboot.

[Qualcomm MinkIPC](https://github.com/qualcomm/minkipc/tree/5d4e5e4186505a3228c2c0ea20cbef11bbba8171)
[Qualcomm quic-teec](https://github.com/qualcomm/quic-teec/tree/736419e25a2036aac3292a10a93e394a90750ca3)
[AOSP Bionic](https://android.googlesource.com/platform/bionic/+/06356e41c5ed7b12220b24c05ba4fdb873b126a7/)
[QCBOR](https://github.com/laurencelundblade/QCBOR/tree/4ace4620d549f22c1163c5b00d3ae0c0dae1d207)
[Linux TEE userspace API](https://docs.kernel.org/userspace-api/tee.html)

## Prepare Uke QTEE listener providers

Extract the nine listener libraries and `libGPreqcancel_svc.so` from the
verified Uke vendor cohort. Use their basenames in a SHA-256 manifest derived
from that verified extraction. Stage the libraries for Android vendor
namespace qualification with host binutils.

```sh
bash src/device/googlebookos/keymint/stage-qtee-listeners.sh \
  "$stock_vendor_lib64" "$verified_listener_hashes" "$listener_output"
```

The stager verifies each digest, the AArch64 Android ELF identity and the
provider's required entry points. `libdrmfs.so` supplies both the file and GP
file services. `NEEDED.tsv` lists the direct ELF dependencies for checking the
target Bionic namespace. The output-protection provider obtains
`libbinder_ndk.so` through the platform's LL-NDK link. Qualify the providers'
initialization, callback behavior and listener acknowledgements against Uke's
QTEE.

Place the signed `uke-qtee-listenerd` at `/vendor/bin/qseecomd` in the
GooglebookOS test image with the existing `tee_exec` context and the Android
`vendor.qseecomd` init definition. Stage the matched listener providers and
QTEE libraries in `vendor/lib64`. The daemon runs the OEM initializers, moves
to Android's system user and group with the OEM capability set, and registers
the callbacks using memory allocated by the same native QTEE context.
It publishes readiness after all ten registrations return success. Exercise
the endpoint, property updates, OEM callbacks and restart under the fitted
Android SELinux policy before selecting this service for a device release.

## Stage native TEE policy for Mica 202604

Use the split SELinux inputs from the verified Mica system, system_ext,
product and vendor images. Prepare these paths in the input directory.

| Input | Origin |
| --- | --- |
| `plat.cil`, `plat-mapping.cil`, `plat-genfs.cil` | Platform policy, mapping for 202604 and genfs policy for 202604 |
| `system_ext.cil`, `system_ext-mapping.cil` | System extension policy and mapping for 202604 |
| `product.cil`, `product-mapping.cil` | Product policy and mapping for 202604 |
| `vendor.cil`, `vendor-pub.cil` | Vendor policy and its versioned public policy |
| `plat-compat.cil`, `system_ext-compat.cil`, `odm.cil` | Corresponding compatibility or ODM policies when present |

Provide the extracted vendor `etc` directory and a host `secilc`
with neverallow checking.

```sh
bash src/device/googlebookos/keymint/stage-qtee-mica-policy.sh \
  "$mica_split_cil" "$mica_vendor_etc" "$qtee_policy_output"
```

The output contains the changed paths under `vendor/etc`. It keeps the
original Android policy and adds read access for the KeyMint domain to
the TEE sysfs class. It applies the existing `tee_device` context and
system group access to the normal Linux TEE clients. Rebuild and seal
vendor with those files and the matching listener daemon. Verify the
node context, QTEE version ioctl and client identity on fitted Uke.
The fitted bootconfig also supplies `ro.boot.bootdevice` for the existing
Qualcomm init alias. The staged contexts assign the stock SSD type to
the `ssd` partition path under Uke's UFS controller.

Use `--external-boot` with the external GPT UUID bootconfig. In that
image the existing Qualcomm alias points at `/dev/block`. Its `by-name`
entries come from Android's boot-device selection. The staged contexts
assign the SSD label to that selected device's `by-name/ssd` entry.

## Stage Uke's native Gatekeeper HAL

Extract the Qualcomm Gatekeeper service and its init file, the
`lib64/hw/libqtigatekeeper.so` library, the Cliffs VINTF manifest and
`build.prop` from the verified Uke vendor payload. Supply a SHA-256
manifest with the five input basenames. The Mica vendor input must
already contain the staged native Keymaster client, the existing
Gatekeeper and Secretkeeper init files, the Gatekeeper, Weaver and
Secretkeeper VINTF fragments, and the adapted vendor `build.prop`.

```sh
bash src/device/googlebookos/keymint/stage-qtee-gatekeeper.sh \
  "$uke_gatekeeper_inputs" "$uke_gatekeeper_sha256" "$mica_vendor" "$gatekeeper_overlay"
bash src/device/googlebookos/keymint/stage-qtee-mica-policy.sh --native-gatekeeper \
  "$mica_split_cil" "$mica_vendor_etc" "$gatekeeper_policy_output"
```

Merge the Gatekeeper overlay with the vendor composition. On an
already-staged native QTEE image, compare the unchanged policy fields
against the base and apply the updated `vendor_sepolicy.cil` and
`precompiled_sepolicy` under `vendor/etc/selinux`.

The stock Uke provider inherits Mica's AIDL v1
`android.hardware.gatekeeper.IGatekeeper/default` declaration and starts
after the native QTEE listener registrations succeed. Init stops the
provider on loss of listener readiness and when the listener daemon
stops or restarts. The native overlay disables Mica's Trusty VM settings
and omits the VM's Weaver and Secretkeeper instances from the device
manifest. Use a clean installation for this provider choice. Qualify
KeyMint, Keystore2, Gatekeeper PIN enrollment and unlock after a reboot
on fitted Uke. Verify device-encrypted and credential-encrypted storage
on disposable media.

## Build the vendor EROFS image

Place the staged files in one overlay directory with paths relative to
`vendor`. The builder takes the SHA-256 of the verified raw AVB vendor
image, the platform file contexts and the image signing key.

```sh
bash src/image/build-googlebookos-vendor.sh "$mica_vendor_img" \
  "$verified_vendor_sha256" "$platform_file_contexts" "$vendor_overlay" \
  "$signing_key" "$logical/vendor.img"
```

Use erofs-utils with per-path metadata extraction, `fakeroot`, the
extended-attribute tools, `matchpathcon` and `avbtool` on the host.
The builder preserves the original ownership, modes and attributes
of replaced files. It obtains labels for new files and directories from
the effective vendor or platform contexts. It reads back the staged contents and
metadata from EROFS, retains the source partition capacity and FEC
mode, then verifies the new AVB hashtree.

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

The Fedora replacement packager also needs `unpack_bootimg`, `dtc`,
`fdtget` and `fdtoverlay`. It checks the Uke DTBO and the four original
vendor base selectors, resolves the overlay against the fitted Cliffs7P
base and records both input digests in `fastboot-plan.json`. Verify the
live ABL-selected panel and the kernel's resulting device tree on Uke.

The resulting super image occupies the shared `super` partition. A device
currently using it for Fedora swap and recovery needs an independently
verified storage migration and recovery path. The plan covers the boot
cohort and super payload. Userdata and metadata provisioning depend on
the installation and encryption policy for the target device.

[Android dynamic partition layout](https://source.android.com/docs/core/ota/dynamic_partitions/implement)

## Build the Fedora replacement archive

Measure the fitted partitions in bootloader Fastboot mode. The report
includes `metadata` and `userdata` and omits the device serial.

```sh
bash src/device/measure-googlebookos-fastboot.sh "$serial" > "$geometry"
```

The replacement archive admits the measured sizes at Fastboot
preflight and writes both boot cohorts, `super`, `metadata` and
`userdata`. The last two writes install a new ext4 metadata image and a
blank userdata header. The Android fstab keeps metadata encryption and
file-based encryption enabled so vold can create `/data` on first boot.

Build the Uke vendor filesystem with the filtered mount table. The
generator keeps Android's logical, boot, metadata and data entries.
Qualify fitted firmware providers before introducing their mount rules.

```sh
bash src/device/googlebookos-uke-vendor-fstab.sh "$reference_fstab" > "$uke_fstab"
bash src/image/package-googlebookos-replacement.sh "$geometry" "$boot" "$logical" \
  "$signing_key" "$rollback_index" "$reserve" "$archive"
```

The packager reads the actual EROFS `/etc/fstab.android-desktop` with
`dump.erofs`, requires the Uke mount contract, verifies the signed AVB
cohort and writes one ZIP64-compatible Fastboot archive. It also uses
`mke2fs`, `e2fsck`, `zip` and `unzip` on the host.

For the hardware-wrapped key trial, pass `--hardware-wrapped-keys` to the
fstab generator before rebuilding the vendor image. Pass the same option
to the packager. It checks the resulting fstab and records the choice in
`fastboot-plan.json`. This variant uses Android 17's `wrappedkey` format
for fscrypt v2 and metadata encryption. It requires a clean userdata
volume and a UFS queue that supports the Linux block crypto key
generation and preparation ioctls. Check wrapped-key I/O and persistence
on fitted Uke before release.

The replacement destroys the installed Fedora root and its rescue in
`super`. Retain a verified Fedora restoration archive and any files to
keep before the installation. Use the tablet's unlocked bootloader mode
and the client from the signed `uke-fastboot-host` package. Its partition
size comparison trims whitespace returned by the bootloader and requires
an exact match. Pass the absolute ZIP path to the client.

```sh
/usr/libexec/uke-fastboot-host/fastboot update /absolute/path/to/test.zip
```

Fastboot extracts `super.img` to a temporary file before writing it to
the device. Set `TMPDIR` to a directory on a disk with sufficient space
for the unpacked image when the default temporary filesystem is too small.

### Capture the first boot over USB

For a diagnostic archive, use the kernel composer's `--first-boot-usb`
option for the vendor ramdisk and boot image, then pass the same option
to `package-googlebookos-replacement.sh`. The packager verifies the
diagnostic entrypoint and requires an unlocked Uke bootloader.

Place `--skip-reboot` before `update`. After the update, extract
`capture-first-boot.sh` from the archive and start it on a Linux host with
access to the ACM device. Reboot the tablet while the collector is waiting.

```sh
unzip test.zip capture-first-boot.sh
bash capture-first-boot.sh googlebookos-first-boot.log
```

The collector matches the `Uke GBOS first boot log` device. It saves the
retained kernel messages and new records until capture ends. The test
image enables the USB log on each boot for up to 180 seconds after the
endpoint starts. A failure before USB setup produces no USB stream.

### Restore the installed Fedora system

Measure the unlocked Uke bootloader with `measure-googlebookos-fastboot.sh`
before the trial. Keep the measurement with the offline snapshot from the
same device. Capture a clean, unmounted Fedora root and quiesce swap and
rescue before reading `super`. Save both copies of `boot`, `vendor_boot`,
`init_boot`, `dtbo` and `vbmeta` in addition to the shared `super`,
`metadata` and `userdata`. Name each file for the physical destination,
for example `boot_a.raw`. Every raw file must have its measured partition
length. For an unencrypted ext4 block device, `e2image -ra` copies the
filesystem's allocated blocks into a sparse raw file. If the filesystem
ends before the partition boundary, extend that file with holes to the
measured partition length. [e2image documentation](https://github.com/tytso/e2fsprogs/blob/master/misc/e2image.8.in)

```sh
bash src/image/package-googlebookos-fedora-restore.sh "$geometry" "$offline_snapshot" "$restore_zip"
```

The packager checks the offline ext4 filesystem and the installed Fedora
rescue and swap layout. It preserves distinct boot payloads for the two
slots. It writes the original slot to `restore-plan.json` and the image
hashes to `SHA256SUMS`. The ZIP contains the installed Fedora files and
accounts. Store it privately and retain the archive digest with the
original device and snapshot record.

Measure the same tablet again after entering bootloader Fastboot. Use the
saved archive digest to verify the ZIP against its current partition
geometry. The verifier reads the ZIP directly and reports the slot saved
in the restoration plan.

```sh
bash src/device/measure-googlebookos-fastboot.sh "$serial" > "$current_geometry"
bash src/image/verify-googlebookos-fedora-restore.sh \
  "$restore_zip" "$restore_sha256" "$current_geometry"
```

Use `fastboot --skip-reboot update` with the verified restore ZIP. Once
the whole transfer succeeds, set the slot
recorded in the plan and reboot. The Fastboot client checks all 13
reported partition capacities before flashing. A physical restore is complete
when the original Fedora root and rescue can boot on the captured device.

## ChromeOS recovery root verification

Use `inspect-chromeos-recovery-root.sh` on three regular partition files
from a ChromeOS recovery disk. Pin the SHA-256 of the full `KERN-A`
partition from a trusted copy of the recovery image. The tool checks both
vboot kernel bodies with `futility`, the `KERN-B` hash bound into
`KERN-A`, and the complete `ROOT-A` data and tree with `veritysetup`.
The supplied SHA-256 is the trust anchor for this host check.
[ChromeOS recovery init](https://chromium.googlesource.com/chromiumos/platform/initramfs/+/refs/heads/main/recovery/recovery_init.sh)

```sh
bash src/image/inspect-chromeos-recovery-root.sh "$kern_a_sha256" "$kern_a" "$kern_b" "$root_a" > verity-plan.json
```

The JSON supplies the values for a mainline Linux dm-verity table. It
covers a single read-only SHA-256 target with 4 KiB blocks and a hash
tree on the same partition. The host check converts the ChromeOS
`hashstart` sector offset to mainline hash-block units. The boot
environment supplies the fitted block device. Test the unmodified root
first on a disposable Arm guest. Full boot on Uke also needs the
fitted boot chain, ChromeOS stateful storage and board services.
[Mainline dm-verity table format](https://docs.kernel.org/admin-guide/device-mapper/verity.html)

### Test VirGL on the verified ChromeOS R158 root

`packaging/uke-chromeos-virtio-mesa.spec` builds the matching Mesa
revision with VirGL and Softpipe in the AArch64 COPR chroot. Prepare the
Fedora 42 build sysroot archive as its second source. The helper checks
the Fedora signatures and the spec pins the resulting archive hash.
Meson uses those headers and libraries for the target. The build checks
the resulting glibc symbol versions and absence of embedded library
search paths. Verify the signed artifact and its `SHA256SUMS` before
staging its Gallium library.

```sh
bash packaging/prepare-chromeos-virtio-mesa-sysroot.sh "$rpm_sources"
```

```sh
bash src/image/stage-chromeos-virtio-gallium.sh \
  "$verified_root_a" "$signed_gallium_library" "$capsule_output"
```

The stager checks the AArch64 ELF SONAME and the Gallium imports used
by the original EGL library. It copies the reference SELinux file label
and verifies the capsule contents by reading them back. In the VM,
verify `SHA256SUMS`, mount the capsule with a read-only loop device, and
bind its library read-only at `/usr/lib64/libgallium_dri.so` before
executing the original `/sbin/init`. Record the browser's EGL result and
the `login-prompt-visible` event independently. The test runs from the
original dm-verity root with the virtual GPU selected in QEMU.

### Stage the ChromeOS Uke model configuration

Use the verified `ROOT-A` and the pinned ChromiumOS host config
generators. Obtain `configfs.py` and `identity_table.py` from
`chromeos-config/cros_config_host` at platform2
`1b3e1790af4b464d08c97ef2d388c0698389fac2`. The staging tool checks
their digests and runs the generators with host Python. It emits model
data in a small ext4 capsule. [ChromiumOS host generators](https://chromium.googlesource.com/chromiumos/platform2/+/1b3e1790af4b464d08c97ef2d388c0698389fac2/chromeos-config/cros_config_host/)

```sh
bash src/image/stage-chromeos-uke-board.sh \
  "$verified_root_a" "$chromiumos_config_host_sources" "$board_capsule"
```

Verify `SHA256SUMS` and include the capsule in the test initramfs.
After mounting the verified root, check `root-inputs.sha256` against
the original model files. Loop-mount the capsule read-only and verify
`board-files.sha256`. Bind its two files read-only over
`/usr/share/chromeos-config/identity.bin` and `configfs.img` before
handing off to the original init. The boot environment provides
`Senemos_Uke` as the FRID prefix at
`/firmware/chromeos/readonly-firmware-version` for this model.
Check `crosid -f CONFIG_INDEX` and `cros_config / name`.
The model contains the fitted device's basic hardware descriptions.
Native board identity handoff and per-device services need physical
qualification.

The ChromeOS TPM userspace expects the firmware to close the TPM2
platform hierarchy before handoff. Verify `phEnable=0` at this boundary.
In the Arm VM, the verified root startup then reused its TPM-backed
stateful key. Test reuse by recording the `encstateful` filesystem UUID,
writing a file on that filesystem and confirming both survive another
boot. The fitted Uke also needs an authenticated TPM transport and a
firmware path that can perform this handoff. [ChromiumOS vboot TLCL](https://chromium.googlesource.com/chromiumos/platform/vboot_reference/+/72043688a9842a31a92e4829fe71ee94c4939fc8/firmware/lib/tpm2_lite/tlcl.c)

ChromeOS also keeps a separate fscrypt vault across warm reboots. Supply
`/dev/pmsg0` through `ramoops` in reserved RAM and keep ext4 encryption
enabled on `STATE`. Validate by writing and reading a test file inside
the encrypted vault across a warm reboot. Run a cold-start control to
check that the RAM-only key was lost and TPM-backed `encstateful` data
still survive. [Linux ramoops](https://docs.kernel.org/admin-guide/ramoops.html)

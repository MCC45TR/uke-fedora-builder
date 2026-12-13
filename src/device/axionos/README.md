# AxionOS logical images for Uke shared boot

The preparation tool uses Delano's AxionOS 2.9 NOESIS Vanilla release for Uke
dated 2026-11-23. It installs the signed Senemos QTEE transport, retains
AxionOS's KeyMint and Gatekeeper services, and stages the matching vendor and
ODM SELinux policy. The vendor USB controller property points to the Senemos
UDC. Android continues to authorize USB debugging through its ADB key store.
The vendor fstab mounts the fitted persist partition read-only and omits
journal recovery and fsck. The Android userdata and metadata entries retain
their encryption and mount configuration.
On first use of a separate Android metadata area, Vold provisions its own
keys without requesting a device-wide KeyMint key deletion. The logical
image receipt binds this setting to the prepared vendor property file.

```sh
src/device/axionos/prepare-uke-logical-images.sh \
    STOCK_IMAGES PLATFORM_POLICY_TREE QTEE_RPM COPR_TRUST_DB VERITYSETUP NEW_OUTPUT \
    [SHARED_BOOT_CORE_RPM [STOCK_SYSTEM_IMAGE INIT_BUILD_DIRECTORY_OR_RPM [INIT_RPM_SHA256]]] \
    [--native-graphics ADMITTED_ZAP LATE_BUNDLE BUNDLE_SHA256 [--activate-native-graphics]]
```

`STOCK_IMAGES` contains the raw `vendor.img` and `odm.img` reconstructed from
the pinned OTA. `PLATFORM_POLICY_TREE` uses Android mount paths for the
`system`, `system_ext` and `product` SELinux inputs listed in
`uke-2.9-20261123/qtee-policy-lock.json`. It also contains
`system/etc/selinux/plat_file_contexts`. The tool checks these files against
the release hashes. It verifies the QTEE RPM against the supplied COPR
trust database.

Pass the matching signed `SHARED_BOOT_CORE_RPM` when the shared boot manifest
contains the AxionOS boot module verifier. The tool checks its signed release,
AxionOS profile and verifier digest. It replaces the stock module service
entrypoint and makes normal boot and charger mode wait for the verified
Senemos first-stage module set. The output records the shared boot image
and verifier digests for AVB pairing.

Run this on the development host with Android's `avbtool`, `secilc`,
`matchpathcon`, e2fsprogs, RPM utilities, `readelf`, `jq` and `xxd`
available. `VERITYSETUP` names the host executable. The host stages image
copies on the output filesystem, so reserve space for both raw images and
temporary Merkle trees and FEC data. Copy-on-write filesystems can share
the stock image blocks.

The output contains the prepared logical images, their SHA-256 and verity root
digests, and the recorded input identities. Each image retains its stock
capacity and two-root FEC geometry. Use the output directory as the
logical-images input to `boot/image/prepare-axion-unified-vbmeta.sh` in the
Senemos kernel repository.

## Optional native firmware staging

For a detached host overlay, use `stage-uke-qtee-policy.sh AXION_MOUNT_TREE
NEW_OUTPUT --native-firmware ADMITTED_ZAP`. The mount tree includes the four
firmware files from the pinned OTA listed in `native-firmware-lock.json`.
Supply the locally admitted ZAP named in that lock as a regular file.
The overlay contains five verified aliases under `vendor/firmware/uke-native`
and matching per-file SELinux labels.

Pass `--native-graphics` to `prepare-uke-logical-images.sh` to include this
firmware and a `prepare-uke-vendor-dlkm.sh` output directory in one logical
cohort. `BUNDLE_SHA256` pins that directory's `SHA256SUMS` file. The producer
requires the signed shared-boot core RPM and compares all 19 modules in the
image with their complete bytes in that RPM. The logical images manifest marks
the staged cohort as `staged`.

Add `--activate-native-graphics` to enable the normal Android post-fs loader.
The signed core must declare `firmware-readback-v1` and contain its matching
helper mode. Vendor init sets the firmware path after the first-stage module
gate, and the helper checks that path in the `vendor_modprobe` domain before
loading the verified cohort. The manifest records `firmware-readback-v1` and
the SHA-256 of the updated `/vendor/etc/init/hw/init.qti.kernel.rc`.
Activation also labels the `/dev/dri/renderD128` character device as
`gpu_device` so the allocator can open the Adreno render node through
the policy's existing GPU permissions.

`stage-uke-touch-input.sh STOCK_ODM_IMAGE NEW_OUTPUT` verifies the pinned
ODM image and stages its stock IDC and key layout under the Senemos
`Xiaomi_Pad_7_Touchscreen` name. The output includes the donor paths for
preserving the file labels during image assembly. The driver's device tree
supplies the touchscreen position transform.

## Private laboratory ADB key

`prepare-uke-lab-adb-product.sh STOCK_PRODUCT_IMAGE OWNER_ADB_PUBKEY
OWNER_ADB_PUBKEY_SHA256 VERITYSETUP NEW_OUTPUT` prepares a separate
`product.img` for an explicitly authorized test installation. Provide one
Android ADB public key. The tool strips its optional host comment and stages
it at `/product/etc/security/adb_keys`, the existing `/adb_keys` target.
The product image retains its partition size and verity geometry. The
unsigned footer and `lab-adb-product.json` identify the exact image for
subsequent private AVB pairing.

Pass `--lab-adb-product PRODUCT_DIR RECEIPT_SHA256` before the regular
arguments to the kernel repository's `prepare-axion-unified-vbmeta.sh`.
The system companion must match the common boot input. The receipt digest
is the SHA-256 of `lab-adb-product.json`. Keep this exact `product.img`
with the new `vbmeta_system.img` and their AVB receipt.

The companion adds the key only. USB debugging still uses the device's
developer setting and stock USB gadget path. Use this companion with
disposable test data and confirm that the approved host is accepted and a
different host is refused. Normal logical image preparation has no lab key
input.

## First-boot OTA isolation

`prepare-uke-p3-ota-isolation.sh STOCK_SYSTEM_EXT_IMAGE VERITYSETUP
NEW_OUTPUT` prepares a separate private `system_ext.img` with the stock
`org.lineageos.updater` APK omitted. The standalone image retains the stock
partition size and verity geometry and needs authorized AVB pairing.
Pass `--p3-ota-isolation SYSTEM_EXT_DIR RECEIPT_SHA256` before the regular
arguments to the kernel repository's `prepare-axion-unified-vbmeta.sh`.
If using the ADB key companion, put its option first. The isolation receipt
digest is the SHA-256 of `p3-ota-isolation.json`. Keep the exact
`system_ext.img` with the emitted `vbmeta_system.img` and AVB receipt.

This removes the ROM's scheduled update checks and app install entry point.
Use disposable test userdata and independently confirm that the trial slot
has no pending update or snapshot merge. Android's stock update engine and
verifier still handle boot health and any previously staged update state.

Pass `--native-graphics` to `prepare-uke-logical-images.sh` to include this
firmware and a `prepare-uke-vendor-dlkm.sh` output directory in one logical
cohort. `BUNDLE_SHA256` pins that directory's `SHA256SUMS` file. The producer
requires the signed shared-boot core RPM and compares all 19 modules in the
image with their complete bytes in that RPM. The logical images manifest marks
late activation as `staged`. A runtime loader needs a verified firmware path
readback before loading through Android's `vendor_modprobe` domain.

## Android init source

`prepare-uke-init-source.sh AXION_SYSTEM_CORE NEW_OUTPUT` stages the patched
`init/Android.bp`, `init/property_service.cpp` and their source receipt for the
Senemos AxionOS build tree.
Use the system/core revision in `uke-2.9-20261123/init-source.json`. The
output disables AxionOS's compile-time `SPOOF_SAFETYNET` defaults. This keeps
the bootloader-reported verified boot and lock state. The same setting guards
the late vbmeta size rewrite and the system-UID vbmeta digest exception. The
patched files are build inputs for the normal Android init targets.

The ARM64 module build uses the AxionOS platform manifest commit
`6c9511920c8ca6202f4354c6eb9af1ee73ad9184` as the manifest origin and
`uke-2.9-20261123/init-platform-lock.xml` as the source lock. The lock pins
all 1,187 candidate project revisions. It combines the official AOSP
Android 16 r4 release revisions, explicit source pins and historical
branch revisions selected by the OTA build date. The stock build's
original checkout receipt is still needed to confirm its project revisions.

Use the AxionOS manifest repository as the Repo origin so its relative
remote URLs resolve correctly. In a fresh Repo checkout, place
`init-platform-lock.xml` in `.repo/manifests` and select it with
`repo init -m init-platform-lock.xml` before syncing projects. The lock
already includes the five product overrides.

`fetch-uke-init-platform.sh REPO_LAUNCHER NEW_CHECKOUT RESERVE_BYTES RESERVE_INODES MAX_SECONDS`
performs that setup and syncs the pinned projects. It checks the free
space and inode budget and stops its own Repo command at the reserve or
deadline. Use `--metadata-only` to initialize the manifest without
syncing projects.

The RPM uses `--batch-storage` to retrieve the same complete pinned
checkout in batches. This option removes duplicate cached large Git blobs
from eligible private object stores after checking their retained files
against the pinned Git tree. The source files, project identities and
worker reserve are kept for the offline build.

Run `verify-uke-init-platform.sh CHECKOUT LOCK_XML LOCK_SHA256 NEW_MANIFEST`
before applying source or toolchain changes. Use the manifest hash in
`uke-2.9-20261123/init-source.json` and the pinned upstream Repo v2.67
checkout. The verifier checks the complete active project set, working
trees and generated paths, then emits the resolved manifest consumed by
the collector.

The stock Uke binary's two vendor init hooks are empty and the OTA uses the
`user` variant. For ABI qualification with the pinned AxionOS platform,
select `aosp_arm64-bp4a-user` and build `init_second_stage`.
`collect-uke-init-build.sh` binds the ARM64 binary, exact resolved manifest
and prepared source to the receipt consumed by the system companion.

`prepare-uke-init-host-arm64.sh AXION_PLATFORM NEW_OUTPUT` stages the
Make and Soong files for a native Linux ARM64 build worker. The input is the
pinned AxionOS checkout with its independently resolved `build/make` and
`build/soong` projects. The output keeps paths relative to the platform
root and includes a checksum inventory. Apply those staged files to the
dedicated ARM64 build tree before running Soong. The native executable selections
include Kati and Soong's shared host output layout, a distinct Clang
compiler version override, bindgen's native libclang and Android r4's ARM64
`nsjail`.
`uke-2.9-20261123/init-native-host-lock.json` identifies the original
platform toolchains and the supplemental ARM64 Go, Clang, Rust and JDK
inputs. The compiler on the ARM64 worker uses Clang r584948b. The product
keeps the Android 16 r4 runtime data from Clang r563880c. The JDK entry
identifies the Temurin ARM64 archive and its release signature.

`stage-uke-init-host-tools.sh NATIVE_HOST_LOCK SUPPLEMENTAL_GIT_REPOS JAVA_INPUTS NEW_OUTPUT`
verifies the local bare or checked-out Git repositories named `go-arm64`,
`clang-arm64` and `rust-arm64`. Supply the pinned JDK archive, its detached
signature and `adoptium-signing-key.asc` in `JAVA_INPUTS`. The staged
inventory covers file contents, permissions and symbolic links.
`fetch-uke-init-host-inputs.sh NEW_INPUT_DIRECTORY` acquires those inputs
in the `repos` and `java` subdirectories. It fetches the locked Clang
and Rust subtrees without fetching the other versions in those repositories.

`build-uke-init-second-stage.sh AXION_CHECKOUT SUPPLEMENTAL_GIT_REPOS JAVA_INPUTS NEW_BUILD_ROOT NEW_OUTPUT`
runs on a Linux ARM64 worker with a fresh dedicated AxionOS checkout. It
verifies the platform before installing the native tools and source patches.
It runs Soong's `nothing` target, then builds only `init_second_stage` and
generates the notice for that module with Soong's license metadata. The
output receipt includes the notice digest. The build root retains the
logs and the checkout contains the staged changes when the command
exits. Use the complete pinned Git inputs and the regular worker sandbox.

`packaging/uke-axion-init.spec` calls these producers on an ARM64 worker.
The COPR job needs network access during source acquisition. The RPM
stages the init and source receipt under `/usr/share/uke-axion-init` for
the image builder.

Pass the pinned raw `system.img` and the rebuilt ARM64 `init_second_stage`
to prepare the system companion. Supply the verified build directory or
the signed ARM64 init RPM. For the RPM, the optional `INIT_RPM_SHA256`
binds the input to the independently recorded digest. The tool verifies
the resolved manifest, image, binary and boot interpreter. It checks strong
dynamic imports against
the libraries in the stock bootstrap namespace. The producer preserves
the original init inode ownership, mode and SELinux label and rebuilds the system
hashtree and FEC. The logical images receipt binds the companion to the
signed shared boot image and identifies the installed init. Boot the pair
and compare Android's trust properties with the bootloader inputs during
qualification.

`prepare-uke-vendor-dlkm.sh STOCK_VENDOR_DLKM VERIFIED_BOOT_PROOF VERIFIED_MODULE_STAGE STAGE_INVENTORY_SHA256 VERITYSETUP NEW_OUTPUT`
assembles the optional AxionOS late module image on the build host. Use the
stock raw `vendor_dlkm.img` from the locked AxionOS build. Supply the admitted
shared-boot proof and the output of the kernel's signed module staging tool.
Select the late module closure there and record its verified
`ramdisk.sha256` digest independently before calling this tool.

The producer snapshots that stage, verifies the inventory, and checks the
module release and dependency order. The new image uses the original
partition size and filesystem geometry. It replaces the contents of
`/lib/modules` using the original ownership and SELinux labels. Module names,
the load list and dependencies use flat `.ko` basenames. The original
`/vendor/lib/modules` symlink supplies that path at runtime.

The producer emits `vendor_dlkm.img` and `logical-overlay.json`. Add the
image to the paired logical image directory and deep-merge the overlay into
its receipt. The top-level AVB producer verifies the new extent and replaces
the `vendor_dlkm` descriptor. Use the existing vendor and ODM producer for
the other logical images.

## Native graphics producer

Use the same verified AxionOS checkout and ARM64 worker inputs for
`build-uke-init-second-stage.sh AXION_CHECKOUT SUPPLEMENTAL_GIT_REPOS
JAVA_INPUTS NEW_BUILD_ROOT NEW_OUTPUT --graphics-only`. This mode prepares
the existing `aosp_arm64` product with the MSM minigbm backend and uses
the `bp4a` release and `user` variant. It checks Soong's resolved minigbm
setting before building the native graphics modules.

The export contains the DRM Composer3 V4 service and reporter, minigbm
Allocator V2 and its shared core and utilities, stable Mapper 5, and the
matching legacy gralloc module. The build verifies the observed versioned
AIDL dependencies and Mapper ELF version. The platform supplies its AIDL,
Binder, Bionic, DRM and UI libraries. Source-exact service configuration
and VINTF fragments are stored beside the binaries. The resolved manifest,
product source and export hashes identify the build input and payload.

Before activating a native graphics profile, verify the installed ARM64
library closure and Android linker namespaces, reconcile registration of
the default Composer and Allocator against the stock providers, and check
the merged VINTF declarations. Profile selection, SELinux path labels and
display and buffer-import qualification belong to the image integration.

### December GMS system input

For the system-only Android 16 GMS profile, run the following from this
directory on the packaging host with the signed ARM64 init RPM and its
independently verified SHA-256.

```sh
bash prepare-uke-gms-system.sh system.img vbmeta_system.img "$init_rpm" \
    "$trust_db" "$rpm_sha256" "$veritysetup" "$new_directory"
```

The input images must match the December 8 Fastboot release. The shared
init build uses its pinned platform source manifest. December has its own
system image, init binary and AVB pins. The builder checks the replacement
ELF against the bootstrap libraries, retains the SELinux label and inode
permissions and refreshes the dm-verity tree and FEC. The output contains
the system image and system-prelink.json. Pass the verified receipt and
its independent digest to the authorized Android signing producer.
The original November OTA path remains separate. The prelink directory
has no boot wrapper or slot assignment and cannot be installed directly.

### December GMS logical module partitions

Use the kernel repository's `tools/build/audit-axion-module-set.sh` on the
signed core first. Retain its independently verified audit JSON digest.
Supply raw stock December `vendor_dlkm.img` and `system_dlkm.img` in one
directory. The host needs e2fsprogs including e2image, kmod, zstd,
avbtool and veritysetup with FEC support.

```sh
bash prepare-uke-gms-dlkm.sh --check-only "$stock" "$core" "$audit" \
    "$audit_sha256" "$veritysetup"
bash prepare-uke-gms-dlkm.sh "$stock" "$core" "$audit" \
    "$audit_sha256" "$veritysetup" "$new_output"
```

The first command exercises the filesystem conversion without exporting
images. The second also requires the matching December boot module helper
and signed core manifest. The staged output contains two logical images,
`dlkm.json` and checksums. Check the inventory, kernel release, core,
certificate and boot digest against the release being assembled. Include
the new verity roots in the signed AVB chain before using those images.

The profile covers the MSM display path, touch and keyboard drivers,
Bluetooth transport and their signed dependencies. The system module
directory follows the common release. The flat vendor directory follows
the native loader. The stage does not activate drivers, configure a HAL
or qualify remaining OEM features for release.

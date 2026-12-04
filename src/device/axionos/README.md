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
    [--native-graphics ADMITTED_ZAP LATE_BUNDLE BUNDLE_SHA256 \
        [--activate-native-graphics [--graphics-userspace-export EXPORT INVENTORY_SHA256 \
            [--activate-turnip TURNIP_RPM TURNIP_TRUST_DB]]]]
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
pinned AxionOS checkout with its resolved `build/make`, `build/soong`,
`prebuilts/misc` and `prebuilts/rust` projects. The output keeps paths relative to the platform
root and includes a checksum inventory. Apply those staged files to the
dedicated ARM64 build tree before running Soong. The native executable selections
include Kati and Soong's shared host output layout, a distinct Clang
compiler version override, bindgen's native libclang and Android r4's ARM64
`nsjail`. The ARM64 musl Rust host resolves its stdlib and source files
from the same pinned toolchain. The AOSP vendorcompat Protobuf definitions
live in a local Soong namespace so the AxionOS definitions resolve globally.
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
Submit the SRPM to the main COPR project with `--enable-net on` for this
build's pinned source acquisition. The RPM stages the init and source
receipt under `/usr/share/uke-axion-init` for the image builder.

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

For a dependency already loaded by the signed Android first stage,
use the kernel's `prepare-late-stage-modules.sh` entry with the complete
ordered closure. It verifies every module before removing the
first-stage copies from the late module paths and dependency files.
The image producer checks the resulting `modules.preloaded` record
against the same boot manifest and binds those names in the logical
image receipt.

To prepare WCN6750 firmware, run
`stage-uke-wireless-firmware.sh UKE_FIRMWARE_RPM WIRELESS_REGDB_RPM RPM_TRUST_DB NEW_OUTPUT`.
Supply the signed package versions in the product lock and a trust database
with the pinned Senemos and Fedora keys. The tool verifies RPM signatures,
file digests and the detached regulatory database signature.

Pass `--wireless-firmware STAGE SHA256` before the other
`prepare-uke-vendor-dlkm.sh` arguments to add the checked files under
`/vendor_dlkm/firmware`. It requires a late WLAN and WPSS module stage.
The output binds the exact firmware inventory in the AVB image receipt.
The loader must make the files available before starting WPSS or ath11k.

For the combined module and firmware image, pass
`--activate-native-wireless` as the last argument to
`prepare-uke-logical-images.sh`. Supply the paired AxionOS system
and init, an activated native graphics cohort and a signed core
that declares `wpss-registration-v1`. The post-fs action binds
four firmware targets and launches the wireless loader. The ODM
policy grants mount access to those targets and read access to
the fitted WPSS subtree. The producer omits the pinned Qualcomm
IWifi service and ICNSS init action, so the Android Wi-Fi framework
can use its nl80211 interface path. It preserves the separate AIDL
supplicant and hostapd services and checks the final vendor and ODM
declarations. Connectivity, concurrency and power behavior require
fitted Android tests.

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
and VINTF fragments are verified against the files installed by Soong and
stored at their final paths under the export's `vendor/` tree. The resolved
manifest, product source and export hashes identify the build input and
payload.

Run `verify-uke-native-graphics-config.sh DEVICE_TREE GRAPHICS_EXPORT` with
`xmllint` on the host after populating vendor and ODM. This checks the actual
init files and VINTF manifests from both partitions for one Composer3 V4,
Allocator V2 and minigbm Mapper 5. The graphics export must come from the
verified platform build.

Pass `--graphics-userspace-export` with the export path and the independently
recorded SHA-256 of its `SHA256SUMS` when building the activated module and
firmware cohort. This path requires `xmllint` and `xsltproc` on the host.
The producer replaces the stock Composer and Allocator registrations and
the Android Mapper declaration. It retains the separate Qualcomm Color and
Postproc service and the vendor mapper declaration. The downstream composer's
DisplayConfig service is absent from this profile's manifest.

The producer verifies the installed bytes, SELinux labels and file modes,
rebuilds the vendor hashtree within the original partition size and checks
the merged vendor and ODM declarations. The receipt binds the graphics
export and the staged file inventory to the resulting logical images.

`--activate-turnip` also requires the read-only inode probe in the signed
boot manifest and the paired system image. It verifies the pinned Turnip RPM and places its library
on the AVB-protected vendor_dlkm image within the original partition size.
Android init binds the library to the reserved vendor path during
`early-fs`. The probe compares the two read-only file handles before the
`fs` action selects Freedreno, system ANGLE and minigbm. The stock graphics
selectors remain available when the probe reports failure. The AVB signer
checks the three AxionOS ANGLE libraries in the paired system image.
The receipt binds these libraries, the Turnip storage and the init script.
Framework compatibility and physical rendering have separate acceptance tests.

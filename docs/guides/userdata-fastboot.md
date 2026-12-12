# Uke userdata test images

22 October 2026 · Uke / SM7675 · Fedora Rawhide AArch64 · original Fedora Plasma.
This private test image includes the firmware and touch data matched to the
current tablet. Do not upload or redistribute the system image. No existing
account, password, SSH key or Wi-Fi connection is copied into the fresh root.

The source profile selects `senemos-uke-linux-kernel-mainline-singleboot`
7.2.12-9. Read the delivered manifest for the actual artifacts. Its exact signed core, modules, DTBs and boot bundle are shared with
the ordinary mainline profile; the singleboot selection targets `userdata`,
while the ordinary profile targets `linux`. The only configured COPR is
`mcc45tr/uke-linux-test`; original Fedora repositories remain available.
Native audio remains disabled in this candidate.

The 22 October source recipe requires the factory WLAN and Bluetooth
capabilities from boot integration `1.5.0` or later. Offline checks reject the
retired standalone bridge packages and power-profile overlay, including its
SELinux module. These source checks do not establish a newly delivered image
or physical first boot of an alternative filesystem.

| File | Target and contents |
|---|---|
| `system.img` / `userdata.img` | Identical Android sparse root image; filesystem from the manifest; target **userdata** |
| `boot.img` | Android boot v4, matched selected kernel, explicit userdata root selector |
| `SHA256SUMS` | Image and record checksums |
| `manifest.json` | Exact artifacts, source and validation limits |
| `rollback/boot_b-before-refresh.img` | Read-only 21 October checkpoint of the running release-17 Linux boot B |

Flashing userdata replaces the entire existing filesystem and erases all Fedora
or Android data stored in that partition. Back up needed files first. The root
filesystem starts at 14 GiB. The manifest's `root_growth` records the audited
growth mechanism: F2FS grows offline before mounting; EXT4/XFS/Btrfs use original
systemd-growfs once before login and retain a completion record. Completed
F2FS growth leaves only a read-only capacity check on later boots. Fastboot
itself does not resize the filesystem. Userdata must be at least
15,032,385,536 bytes and boot B at least 100,663,296 bytes. GPT is not changed.
The existing separate `linux` partition is not an installation target.
Release-14 and release-17 matched module sets are retained alongside the selected
selected kernel in the default F2FS profile. Future EXT4/XFS/Btrfs profiles must
retain kernels with the v2 root-selector ABI and matching filesystem support;
old F2FS-only kernels are not accepted as their rollback set. The rollback
checkpoint is a boot image, not a backup of userdata
or proof of automatic failed-boot recovery.

Use current Android platform-tools and verify the files before manual writes:

```sh
sha256sum -c SHA256SUMS
fastboot getvar product
fastboot getvar current-slot
fastboot getvar partition-size:userdata
fastboot getvar partition-size:boot_b
```

Only after confirming the Uke device, capacities and intended slot B:

```sh
fastboot flash userdata system.img
fastboot flash boot_b boot.img
fastboot set_active b
fastboot reboot
```

Do not run `fastboot -w` or format userdata after flashing: it would erase Fedora.
Boot A is not written. All existing Fedora or Android data in userdata is still
erased. This is a manual test image, not a recovery-flashable installer.

First boot starts original Plasma Setup. Create the account and connect Wi-Fi.
Root password login is locked and no human account is preset. Plasma Setup
creates an administrator in `wheel`; Plasma Login Manager provides subsequent
logins. All packaged translations, glibc locale data and the selected multilingual
fonts/input methods are retained. Some upstream translations may be incomplete.
SSH starts disabled; enable it locally if remote testing is required:

```sh
sudo systemctl enable --now sshd.service
```

SELinux is enforcing, original firewalld is enabled and nftables tools are
installed. Standalone nftables startup is disabled because firewalld manages the
rules. Signed COPR packages provide sensor startup, packaged VRR/brightness
defaults, original Fedora Fastfetch without project configuration and half-RAM swap
initialization. Actual sensor response, VRR continuity and tablet swap activation
still need physical acceptance of this image.

The selected Control channel is `test`. Future software updates use DNF and
COPR; userdata does not need to be flashed again for ordinary package updates.
`uke-control brunch` supplies explicit channel management. Switching channels
does not bypass signature, matched-kernel or boot-update admission checks.

CDC remains manual through `sudo uke-control set cdc on`. The packaged userdata
updater validates, stages and acknowledges boot trials, but refuses an unqualified
alternate early-firmware cohort. Physical A/B recovery remains unaccepted, and
boot A/B does not roll back the shared root filesystem.
The saved boot-B checkpoint can be restored only after verifying its own root
selector and filesystem compatibility. Retaining an old Image does not prove
that it can mount a new filesystem type. This does not restore the userdata that
flashing replaced:

```sh
fastboot flash boot_b rollback/boot_b-before-refresh.img
fastboot set_active b
fastboot reboot
```

Host package, filesystem/metadata, sparse decode and boot/Image checks do not
establish physical boot, ABL root-selector forwarding or hardware acceptance.
Recovery installation and native Uke acceptance of newly composed filesystem
variants remain separate stages. No in-place filesystem conversion is performed.

## Rawhide desktop Fastboot ZIPs from Actions

Run [Image source contracts](https://github.com/MCC45TR/uke-fedora-builder/actions/workflows/source-contracts.yml)
with the exact signed COPR kernel RPM, its reported kernel release and source
commit. Select Testing, Stable or Unstable and choose KDE Plasma or GNOME.
Cutefish uses Unstable. The resulting ZIP is named
`fedora-rawhide-uke-<desktop>-<DDMMYY>-<HHMM>.zip` in Europe/Istanbul time.

The public ZIP contains `boot.img`, `dtbo.img`, `super.img`,
`super_empty.img`, `userdata.img`, a separate `rescue-boot.img` and the
manifest and checksums. The stock Fastboot plan writes super, userdata and
the selected slot's boot and DTBO. The plan needs a matching stock Uke
bootloader and vendor boot. Installation replaces Android userdata and super.
Use the ZIP and matching checksum from the same Actions run.

The Android + Fedora installer defaults to a separate `linux`
root and an automatically reserved 4 MiB `uke_boot_state` partition.
Choose only the Fedora size for this layout. Fedora keeps `/boot` in
its ext4 root and uses a swap file. The existing Android `super` stays
in place. Android retains the original `userdata` partition identity
and at least 64 GiB of capacity. The clean installation requires a
backup and prepares a fresh Android data filesystem.
Enable the optional prompts to request a separate `/boot` for boot files,
an ESP for EFI use, a fixed swap partition or a Fedora rescue partition.
The installer offers image-backed partitions only when the ZIP includes
their images.

| GPT entry | Size and filesystem | Purpose |
| --- | --- | --- |
| `userdata` | At least 64 GiB, f2fs | Android data; the installer keeps its partition identity and recreates its data filesystem. |
| `linux` | From 40 GiB and at least as large as the expanded Fedora image, ext4 | Fedora root and `/boot` in the default layout. |
| `uke_boot_state` | 4 MiB, automatically allocated | Boot choice and shared-kernel update state. |
| `linux_boot` | Optional, from 512 MiB, ext4 | Separate Fedora `/boot`. The ZIP supplies its filesystem image when this option is available. |
| `linux_swap` | Optional, from 1 GiB | Fixed swap area. The PC installer writes a swap header for the selected capacity. Fedora uses a swap file in the default layout. |
| `esp` | Optional, 512 MiB to 4 GiB, FAT32 | EFI files when the ZIP supplies an ESP image. |
| `fedora_rescue` | Optional, large enough for the ZIP's image | Separate Fedora rescue filesystem. |

Extract the scripts alongside the trusted release ZIP and run `install.sh`
on Linux or `install.ps1` on Windows. Select **Android + Fedora** and choose
a local directory for the installation record and backups. The installer
checks the installed Android build, prepares the selected layout and asks
for approval before changing the partition table or erasing Android data.
Keep the tablet on the same USB port while switching profiles. The installer
looks for the Senemos serial interface at the USB location of the selected
Fastboot device. It prompts for the serial device when the match is unavailable
and for the tablet to return to bootloader Fastboot between profiles.

Install Android Platform Tools. The installer uses the PC GPT client in the
ZIP when available for the host architecture. A local `uke-recoveryctl` on
`PATH` or `UKE_GPT_TOOL` pointing to it also works. The ZIP includes the
4 MiB state image generator. Linux also uses `jq`, `unzip`, `gzip` and the
`util-linux` tools, including `mkswap` for the optional swap partition.
Windows uses PowerShell, native Fastboot and the COM port.
Its offline GPT planner uses WSL with the same Linux tools installed in
the WSL distribution. It runs the included Linux GPT
client there when available.
The planner keeps its temporary sparse disk on the Linux cache filesystem
and copies the finished plan and backup metadata to the chosen directory.

Choose **Stok düzene dön** and point it at the saved `original-gpt`
capture to restore the factory partition layout. Keep the entire record
directory with the capture. The installer uses its saved Android boot
backup to restore the original slot when available. A layout-only restore
leaves the tablet in Fastboot for the Android boot image installation.

Use `--preview` on Linux or `-Preview` on Windows if you only want to
save the partition request for review.

After a power or USB interruption, reconnect the tablet in bootloader
Fastboot and use the same ZIP and installation record directory.

```sh
bash install.sh --resume INSTALL_RECORD FEDORA_ZIP RELEASE_SHA256
```

```powershell
.\install.ps1 -ResumeDirectory .\INSTALL_RECORD -Archive .\FEDORA.zip -ReleaseSha256 RELEASE_SHA256
```

The installer captures the current GPT, checks it against the saved
transaction and skips completed operations for that tablet and slot.
It reads the installed boot chain again before offering to reboot.
If power failed while writing GPT itself, use `--resume-gpt` on Linux
or add `-ResumeGpt` on Windows. The device resumes only from exact GPT
checkpoints, after a new confirmation. A partial Fastboot write or erase
keeps its journal for recovery and stops automatic continuation.

On Linux, a partition request can be prepared for review alongside verified
GPT backups from the current and original layout. Use the host
`uke-recoveryctl` build and the bundled state image generator.

```sh
bash src/image/prepare-fastboot-gpt.sh \
    ./uke-recoveryctl bundled REQUEST_DIR CURRENT_GPT ORIGINAL_GPT \
    FEDORA_ZIP NEW_BUNDLE_DIR
```

For stock restoration, pass a dash in place of `./boot-state-image`.
The generated private directory contains the original bytes, replacement
GPT ranges, confirmation phrase and an integrity manifest. Setup also
contains the 4 MiB boot-state image. Preparation checks the replacement in
a sparse PC image. A live installer still needs to bind the GPT backup
to the connected tablet and verify its sector reads and writes.
When both inputs come from Senemos serial capture, supply their capture
directories. Preparation reimports the captures and checks their UFS
identity before including it in `gpt-transaction.bin`. The transaction
also contains the original, current and replacement GPT regions.

The shared ZIP supports receiving a GPT capture from the dedicated
Senemos provisioning profile. Start the profile from the trusted ZIP
while the tablet is connected in bootloader Fastboot mode.

```sh
bash install.sh --boot-profile capture FEDORA_ZIP RELEASE_SHA256
```

```powershell
.\install.ps1 -Archive .\FEDORA.zip -ReleaseSha256 RELEASE_SHA256 -BootProfile capture
```

Use `write` in place of `capture` when the reviewed GPT transaction is
ready. Both commands load the selected profile into memory with
`fastboot boot`. The write profile waits for the PC transaction and its
explicit confirmation.

The Linux client imports the capture
through the host GPT parser. The PowerShell client checks and saves the
same byte stream for import through `import-gpt-capture.sh`.

```sh
bash capture-gpt-serial.sh /dev/ttyACM0 ./uke-recoveryctl NEW_CAPTURE_DIR
```

```powershell
.\capture-gpt.ps1 -Port COM5 -OutputPath .\capture.bin
```

The provision writer takes the reviewed bundle digest and asks for the
exact destructive confirmation. Prepare the bundle from captures of
the same Uke unit. Once the dedicated write profile is running, the
client receives a digest-bound acknowledgement after the tablet verifies
both GPT copies.

```sh
bash apply-gpt-serial.sh /dev/ttyACM0 BUNDLE_DIR REVIEWED_BUNDLE_SHA256
```

```powershell
.\apply-gpt.ps1 -Port COM5 -BundlePath .\bundle -ReviewedSha256 REVIEWED_BUNDLE_SHA256
```

After the write, restart into the read-only provisioning profile and collect
a new capture. Set the tablet back to bootloader Fastboot with the same
device attached. Verify the new capture against the approved bundle.

```sh
bash apply-gpt-serial.sh --verify-readback NEW_CAPTURE_DIR/capture.bin BUNDLE_DIR REVIEWED_BUNDLE_SHA256
```

```powershell
.\apply-gpt.ps1 -VerifyReadback .\post-write.bin -BundlePath .\bundle -ReviewedSha256 REVIEWED_BUNDLE_SHA256
```

Verification checks both GPT copies and the UFS identity from the capture.
Fastboot must report the enrolled Uke serial, an unlocked bootloader, an
idle snapshot state, and the expected sizes of the selected partitions.
The ZIP manifest marks Android + Fedora and stock restoration as available
when the verified shared boot and provisioning images are included. Fedora-only
ZIPs can preview both partition requests.

The clean-install step erases the reviewed Android `userdata` partition
after explicit backup confirmation. Android's first boot initializes the
encrypted F2FS filesystem. The operation records the bootloader
acknowledgement for the same Uke and slot.

```sh
bash apply-gpt-serial.sh --verify-readback POST_WRITE_CAPTURE BUNDLE_DIR REVIEWED_BUNDLE_SHA256 \
    --clean-android NEW_ERASE_RECEIPT
```

```powershell
.\apply-gpt.ps1 -VerifyReadback .\post-write.bin -BundlePath .\bundle -ReviewedSha256 REVIEWED_BUNDLE_SHA256 -CleanAndroid .\erase.jsonl
```

A ZIP with a shared Android cohort also produces a payload plan inside
the reviewed GPT bundle. It maps `userdata.img` to `linux`, verifies the
generated boot-state image, and adds separate boot, EFI or rescue images
only when their corresponding partitions were selected. A separately
selected rescue partition requires `fedora_rescue.img` in the archive.
A layout configured without a swap partition uses the Fedora swap file.

After GPT readback, the same command can stage the selected images in a
new local directory. This requires space for the selected ZIP files as
stored, plus a local operating reserve. The Fedora root is named
`linux.img` in the staging directory. The receipt records the verified
file hashes and the remaining Android slot check.

```sh
bash apply-gpt-serial.sh --verify-readback NEW_CAPTURE_DIR/capture.bin BUNDLE_DIR REVIEWED_BUNDLE_SHA256 \
    --stage-payloads FEDORA.zip NEW_STAGING_DIR
```

```powershell
.\apply-gpt.ps1 -VerifyReadback .\post-write.bin -BundlePath .\bundle -ReviewedSha256 REVIEWED_BUNDLE_SHA256 -StageArchive .\FEDORA.zip -StageDestination .\staged
```

The separate `stage-shared-payloads.sh` and
`stage-shared-payloads.ps1` commands also support offline staging.
The staged files remain subject to the GPT readback and installed
Android cohort checks before flashing.

The Android slot check reads the active slot's fixed boot companions and
logical Android images from the read-only Senemos provisioning profile.
Use the GPT capture that the PC has already verified and the Android
inventory pinned by the release. The report binds the matching image
prefixes to the slot, the UFS identity and the captured GPT.

```sh
bash capture-android-slot.sh /dev/ttyACM0 POST_WRITE_CAPTURE GPT_CAPTURE_SHA256 a \
    shared-android-cohort.json COHORT_SHA256 NEW_SLOT_RECEIPT
```

```powershell
.\capture-android-slot.ps1 -Port COM5 -GptCapture .\post-write.bin -GptSha256 GPT_CAPTURE_SHA256 -Slot a -AndroidCohort .\shared-android-cohort.json -CohortSha256 COHORT_SHA256 -OutputPath .\slot.json
```

For shared boot installation, use a new directory as the output and add
`--backup-boot-chain` or `-BackupBootChain`. The PC saves the complete
boot and AVB partitions after matching the installed Android image
inventory. Keep the backup with the files for this device and slot.
The shared boot transfer checks this backup, the reviewed partition
layout and the staged ZIP. It writes the selected slot's boot image,
then its root AVB metadata. The verified child AVB partition stays in
place. To restore the previous boot and root AVB images while the
reviewed split layout is still present, use the corresponding restore
option with the same backup and a new transfer receipt.

```sh
bash apply-gpt-serial.sh --verify-readback POST_WRITE_CAPTURE BUNDLE_DIR REVIEWED_BUNDLE_SHA256 \
    --write-shared-boot STAGED_DIR ANDROID_BOOT_BACKUP NEW_WRITE_RECEIPT
bash apply-gpt-serial.sh --verify-readback POST_WRITE_CAPTURE BUNDLE_DIR REVIEWED_BUNDLE_SHA256 \
    --restore-shared-boot ANDROID_BOOT_BACKUP NEW_RESTORE_RECEIPT
```

```powershell
.\apply-gpt.ps1 -VerifyReadback .\post-write.bin -BundlePath .\bundle -ReviewedSha256 REVIEWED_BUNDLE_SHA256 -WriteSharedBoot .\staged -AndroidBootBackup .\android-boot -BootReceipt .\write.jsonl
.\apply-gpt.ps1 -VerifyReadback .\post-write.bin -BundlePath .\bundle -ReviewedSha256 REVIEWED_BUNDLE_SHA256 -RestoreSharedBoot -AndroidBootBackup .\android-boot -BootReceipt .\restore.jsonl
```

After the boot transfer, start the read-only provisioning profile again
for the same slot. Verify the shared boot, root AVB and unchanged child AVB
on the tablet using the captured GPT and the completed transfer receipt.
The verification produces a new receipt only when all three digests match.

```sh
bash verify-bootchain-serial.sh /dev/ttyACM0 POST_WRITE_CAPTURE GPT_CAPTURE_SHA256 \
    TRANSFER_RECEIPT TRANSFER_RECEIPT_SHA256 NEW_READBACK_RECEIPT
```

```powershell
.\verify-bootchain.ps1 -Port COM5 -GptCapture .\post-write.bin -GptSha256 GPT_CAPTURE_SHA256 -TransferReceipt .\write.jsonl -TransferSha256 TRANSFER_RECEIPT_SHA256 -OutputPath .\verified.json
```

The Fedora transfer can consume the verified staging directory after the
GPT readback. It takes an exact `WRITE FEDORA` confirmation and creates a
new local receipt. The bootloader must report the selected Fedora
partitions as unslotted. The installer sends the 4 MiB boot-state image
after the Fedora filesystem images.

```sh
bash apply-gpt-serial.sh --verify-readback POST_WRITE_CAPTURE BUNDLE_DIR REVIEWED_BUNDLE_SHA256 \
    --write-fedora STAGED_DIRECTORY NEW_RECEIPT.jsonl
```

```powershell
.\apply-gpt.ps1 -VerifyReadback .\post-write.bin -BundlePath .\bundle -ReviewedSha256 REVIEWED_BUNDLE_SHA256 -WriteFedora .\staged -WriteReceipt .\fedora-write.jsonl
```

Each successful entry in the receipt records the bootloader's transfer
acknowledgement. A failed transfer stops the phase and retains the
receipt. Device-byte verification and Android slot activation are
separate checks.

The setup sender requires the verified payload plan before GPT writes.
After readback, the plan identifies the Android userdata recreation
step and matching-slot boot images. The bootloader slot must contain the
Android system associated with the verified AVB receipt before shared
images can be applied.

The workflow accepts `fastboot_shared_run` together with
`fastboot_shared_receipt_sha256` to include the verified shared Senemos
boot and Android AVB images. The Android producer uploads an artifact named
`android-shared-fastboot` with `axion-cohort.json`, `boot.img`, `vbmeta.img`
and `vbmeta_system.img` at its root. Use the independent SHA-256 of that
exact `axion-cohort.json`. The corresponding Android system must be installed
separately. Direct `fastboot update` uses the Fedora-only flash list.

For the December AxionOS GMS profile, use the paired kernel and logical-image
output and the approved public keys. To verify a set that already includes
the signed root, run this command on the packaging host.

```sh
bash src/image/export-axion-gms-fastboot.sh PAIR_DIR PAIR_SHA256 SIGNED_IMAGES \
    ROOT_PUBLIC_PEM ROOT_AVBPUBKEY_SHA256 CHILD_PUBLIC_PEM DLKM_JSON DLKM_SHA256 NEW_ARTIFACT_DIR
```

To request a root signature from the authorized signing service, leave
`vbmeta.img` out of `IMAGES`. Supply the original December root separately.
Include the signed system child, exact shared `boot.img`, retained
`recovery.img` and all partitions referenced by both AVB images in `IMAGES`.

```sh
bash src/image/export-axion-gms-fastboot.sh \
    --sign-root STOCK_VBMETA_IMG RETAINED_RECOVERY_SHA256 SIGNING_HELPER \
    PAIR_DIR PAIR_SHA256 IMAGES ROOT_PUBLIC_PEM ROOT_AVBPUBKEY_SHA256 \
    CHILD_PUBLIC_PEM DLKM_JSON DLKM_SHA256 NEW_ARTIFACT_DIR
```

Obtain the recovery digest independently from the approved recovery release.
Use canonical OpenSSL RSA-4096 public PEM files. Key digests refer to the
binary AVB public keys. Keep private keys in the signing service. The
executable must implement the `avbtool --signing_helper` interface for
`SHA256_RSA4096`. The helper receives the algorithm and public key path
as arguments, reads the padded message on standard input and returns the
signature on standard output. Run this step only on a trusted signing host
with the approved helper, tools and release records.

The exporter uses the original root as the source of the partition layout
and salts. It preserves the contents of the boot and recovery partitions,
binds their full sizes, verifies the system child and checks the five
changed verity roots before requesting the signature. Both modes require
verification enabled, a matching kernel Image and the December storage
policy. Only the verified export is written to the new directory.

Use the December module producer’s `dlkm.json`. Obtain its digest and the
pair and root public key digests from the release records. The
exporter verifies both AVB signatures, the system chain, every image named in
that chain and the exact signed kernel pairing. It prints the receipt digest
for the Fedora workflow. Upload the output directory as `android-shared-fastboot`.

Both export and ZIP staging check the December stock digests and sizes for
`init_boot`, `vendor_boot`, `dtbo`, `system_ext` and `product`. Keep those
images from the same GMS package. The receipt links the raw Image, signed
module inventory, certificate and DLKM stage to the installed Fedora kernel.

Use `fastboot_components_only` to prepare the Fedora root and matching
rescue and provisioning inputs while Android signing is pending. Pass
that completed run as `fastboot_components_run` when assembling the ZIP
with the signed Android boot assets. The Fedora root needs the installed
selector from the same kernel RPM and Uke Control support for the separate
Linux partition. The KDE Plasma root also needs the Uke Control boot
selector settings. Set `fastboot_host_gpt_build` to the signed
PC client build to include the Linux and WSL planners in the ZIP.

If the Android signing workflow runs in another Uke repository, set
`fastboot_shared_repository` to that repository and provide
`UKE_ANDROID_ARTIFACT_READ_TOKEN` with Actions read access there. The
same `fastboot_shared_run` and independent receipt digest apply. The
assembler checks the Android boot images against the exact Fedora kernel.

For an offline signing producer, the same four handoff files can come from a
GitHub release associated with that producer. Set `fastboot_shared_run` to
`release:<numeric-id>`, supply the independent receipt digest and give the
workflow read access to that release. The workflow checks the receipt before
downloading the three images, then checks the image sizes and digests before
assembly.

For affected unlocked Xiaomi Pad 7 firmware that chains `boot` in stock
`vbmeta`, select `fastboot_boot_avb` in the workflow. The packager adds a
96 MiB `boot` partition footer to `boot.img` and `rescue-boot.img` using
Fedora's host `avbtool` and the public AOSP RSA4096 test key pinned in
`source-contracts.yml`. Keep the bootloader unlocked. Automatic kernel slot
staging requires separate updater support for the AVB-wrapped images.
On the Xiaomi Pad 7 reported in [issue #18](https://github.com/MCC45TR/uke-linux/issues/18),
HyperOS OS3.0.304.0.WOZMIXM refused `fastboot boot` even with stock Android's
boot image. The reported slot boot used the stock DTBO. Keep matching stock
firmware available for recovery.

An archive that includes `vendor_boot.img` can be assembled on a Linux host
from a compatible local OEM image. Use the SHA-256 from the Actions summary and
the independently verified SHA-256 of the local firmware:

```sh
bash src/image/add-fastboot-vendor-boot.sh \
    ACTIONS_ZIP ACTIONS_SHA256 VENDOR_BOOT_IMG VENDOR_SHA256 NEW_OUTPUT_DIRECTORY
```

The builder checks the Uke vendor boot v4 header, base DTB digest, partition
capacity and both input digests. The output directory contains a ZIP with
the original name and its new checksum. The resulting Fastboot plan targets
the selected slot's vendor boot and checks both vendor boot partition
capacities before starting. The local OEM image is for that local archive.
Keep the matching stock firmware for recovery. Archive and Fastboot protocol
checks do not qualify the physical boot or Live Rescue entry.

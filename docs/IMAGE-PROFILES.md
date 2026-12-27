# Fedora image profiles

Use the Fedora workspace entry. With no arguments it opens the menu. Preview the default profile without provisioning a build host by running

```sh
./ukelinux.sh --build image --distro fedora --release rawhide \
  --desktop kde-plasma --shell bash --filesystem ext4 --mode singleboot \
  --channel stable --dry-run
```

Remove `--dry-run` to assemble a development root on a prepared host. A valid selection still needs matching signed packages and sufficient space. No tablet is required.

| Input | Default | Other values and limits |
|---|---|---|
| Release | `rawhide` | `45` waits for native Stable inputs. Dev lacks a Fedora 45 target. |
| Desktop | `kde-plasma` | `kde-mobile`, `gnome` |
| Shell | `bash` | `fish` is recommended for new accounts. `zsh` is also available. Existing accounts and root retain their shells. |
| Filesystem | `ext4` | `btrfs`, `xfs` and `f2fs` are experimental. `zfs` requires matching signed OpenZFS, root pool and recovery support. |
| Boot | `singleboot` | `multiboot` is experimental. `singleboot-ab` requires independent rescue and verified rollback. |
| Channel | `stable` | `dev` selects the existing Rawhide development repository. |

The resolver accepts `kde`, `plasma-mobile` and `unstable` as compatibility aliases. Only Stable and Dev are selectable. An existing kernel's `-unstable` suffix is part of its ABI. A channel label does not change it.

Rawhide Dev installs Uke packages from `mcc45tr/uke-linux-dev`. The online
assembler uses a separate, checksum-pinned Stable build of `uke-image-tools`
inside the worker. Its key and repository stay outside the Dev root.

### Root encryption on Dev

Plasma Mobile omits Plasma Setup. It requires a compatible account provisioning
step in Recovery before first login. The image has no default credentials.
Do not install Mobile without that step. Encryption remains available in
Uke Control (Qt) after login.

The ext4 Fastboot images start unencrypted. On desktop Plasma, Plasma Setup offers encryption
when creating the first account. To enable it later, use **Storage** in
Uke Control (Qt) on Plasma or **Status → Encrypt Linux disk** in Uke Control
(GTK) on GNOME. Back up your data, connect power
and charge to at least 80%. Both boot slots must contain compatible kernels.
The installer preserves the other slot, so a signed update may be necessary.

The hardware key unlocks the encrypted root automatically. Keep the original
account password for recovery even if you later change your login password.
An unlocked bootloader allows other operating systems to run on the tablet,
which limits the protection available from automatic unlock.

## Archives and installation

The standard workflow combines KDE Plasma and GNOME with LinuxOnly and Linux+Android. Every worker consumes the same checksummed core and selected kernel. Each uses Bash and ext4. Each archive has its own SHA-256 list. Names use Europe/Istanbul packaging time, for example `fedora-rawhide-gnome-bash-ext4-singb-131226-0940.zip`. Keep the two channels in different directories.

**LinuxOnly** (`singb`) uses userdata for Fedora and super for swap and independent rescue. Installing a full archive erases Android userdata. Back up your files and confirm your independent recovery path first. Only run `fastboot update <verified-linuxonly.zip>` with a released archive for the exact device and layout. Keep normal kernel updates on the signed DNF path. Boot rollback cannot restore shared data.

**Linux+Android** (`multib`) requires separate esp and linux partitions. The development ZIP has no automatic flash tasks. Extract it into an empty directory after checking the outer digest. Run the following read-only checks with the serial from `fastboot devices`. PowerShell requires a recent version and Fastboot on PATH.

```sh
sha256sum --check --strict SHA256SUMS
bash install.sh "$serial" "$(jq -er .esp_bytes manifest.json)" "$(jq -er .root_raw_bytes manifest.json)"
```

```powershell
$m = Get-Content -Raw .\manifest.json | ConvertFrom-Json
.\install.ps1 -Serial $serial -EspRawBytes $m.esp_bytes -LinuxRawBytes $m.root_raw_bytes
```

The preview checks device state and partition capacities. Stop if either partition is missing. Stock Fastboot installation, GPT edits and physical EFI boot remain unqualified. Never use a LinuxOnly update ZIP to install beside Android.

The worker-only `scripts/prepare-efi-update.sh` prepares a signed, content-addressed EFI candidate plus `update.json` for a future manager. It requires an isolated ARM64 worker populated with the verified kernel family, matching drivers and signing credentials. It refuses forced command lines. It neither changes the live ESP nor activates the candidate.

**LinuxOnlyAB** (`sbab`) is reserved. The capacity calculator accepts measured super size, metadata overhead, used root bytes, peak extra transaction bytes and reserve bytes. It never accesses a block device. A positive headroom estimate does not qualify a system update.

## Boot verification

The Xiaomi bootloader stays unlocked. An unlocked loader can accept a replacement boot stage, which limits the hardware trust guarantee. A signed RPM, Android AVB footer, kernel lockdown or signed EFI file alone cannot demonstrate firmware enforcement. The qualification tool runs on the PC only. Its PE output is unsuitable for Android boot partitions. It checks the kernel, embedded initramfs, device tree, overlay bytes, command line and stub. Applying the correct overlay, preserving firmware data, enforcing the EFI trust policy, and returning to a working slot all require independent on-device verification.

See [Android device states](https://source.android.com/docs/security/features/verifiedboot/device-state) and [Linux module signing](https://docs.kernel.org/admin-guide/module-signing.html).

### PC-only qualification

Run `scripts/qualify-singleboot-uki.sh PRODUCTION TRUSTED_RPM_FINGERPRINT KEY CERT NEW_DIRECTORY` on the x86_64 build PC. Use an independently authenticated RPM fingerprint and a disposable signing pair. The command expects the local signed production layout. Keep private keys outside all input, output and source directories.

For a separate firmware test, point `UKE_TEST_EDK2_DIR` to the absolute directory containing Fedora AArch64 `QEMU_EFI.qemuvars.fd` and `vars.secboot.json`. The test needs QEMU with the uefi-vars device, dosfstools, mtools and xxd. It uses a temporary copy of the emulator's variable template. It requires the firmware to start the signed file and deny the modified kernel and modified embedded initramfs. The VM only tests EFI image admission. It cannot establish Uke kernel startup, board firmware behavior or hardware recovery.

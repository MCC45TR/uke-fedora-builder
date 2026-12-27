# Uke Linux Recovery 3.22.2

See the [file manager](FILETOOLS.md), [Rust shell](SHELL.md), [system diagnostics](DIAGNOSTICS.md) and [command reference](COMMANDS.md).

The power key locks the screen. Swipe up to reveal sign-in or release a short drag to return.
Drag the brightness track or a partition size slider, and scroll file lists vertically.
After the first local sign-in, Recovery tries the last eligible saved Wi-Fi profile.
The install wizard displays the declared desktop, filesystem, shell, boot layout,
channel and kernel even for unsigned Fastboot ZIPs. A declared profile does not grant
write access. Only signed archives can be staged. Archive scripts are never run.
USB serial and ADB wait up to 20 seconds for the host in the background.
A setup timeout preserves the local session after revalidating the account.


Recovery reads the private clock anchor from the read-only Fedora installation
and verifies the complete regional ADSP firmware set in RAM before loading it.
The PMIC clock and charging limits stay under firmware control.
Under Settings → Display and CPU, choose CPU auto (schedutil) or CPU saver
(powersave) for this boot. Neither option changes frequency limits.


This development target combines a Senemos ARM64 kernel, a Rust PID 1 and a
C++20 interface on the internal DSI connector. It uses libdrm, FreeType and
evdev directly. Only the independent initramfs starts the Recovery interface.
The development carrier is unsigned. **Do not flash it.**

The home screen groups files, connections, backups, health, diagnostics, repairs,
system storage and settings. Use the footer to lock the screen, open the terminal,
select a boot target or restart. Tap the status area for device details.
Preview 910–913 shows the backup, repair, system and settings menus. Use
810–813 for their portrait layouts.

## Build and preview

Use the Fedora builder toolchain with Rust, C++20, libxcrypt, libdrm and
FreeType and zlib headers, Noto Sans, OpenSSL with development headers, rsync, GNU tar, zstd and user namespaces.
Run these commands from this directory with a private output directory.

```bash
out=$(mktemp -d)
./test.sh "$out"
"$out/host/recovery" --version
"$out/host/recovery" --preview 0 /usr/share/fonts/google-noto/NotoSans-Regular.ttf > "$out/home.ppm"
"$out/host/recovery" --preview 12 /usr/share/fonts/google-noto/NotoSans-Regular.ttf > "$out/auth.ppm"
```

Preview mode uses synthetic statistics. The last digit chooses home, USB,
authentication, disk warning, reset, confirmation, sharing or status (0–7).
The tens digit selects the quarter turn.
The extended native gallery uses 100 for home, 101 for USB, 102 for
authentication, 108 for the terminal, 111 for the lock screen, 112 for
health, 113 for local kernel channels, 117 for files, 125 for the terminal menu,
126 for the repair warning and 186 for a writable CHROOT. Network and recovery examples use 187–195. Views 500–519 show USB, battery, UFS, filesystem checks, recovery, advanced networking, archives, setup and progress. Settings use
130–137, layout planning and physical partitions 140–154, diagnostics 160–164 and error QR codes
170–174. Add 100 for portrait. These examples do not open a device.
Preview 99 runs navigation and layout assertions without printing an image.

Offline partition operations require PID 1 and a matching POCO Pad X1 device tree.

For a cross-build, supply the existing Senemos host toolchain, matching
Fedora ARM64 sysroot and Rust standard library, QEMU user and system paths.
Set `DRM` and `FT` to the include directories when using extracted headers.
The kernel configuration transformation retains the Uke boot argument
selector and enables a separate initramfs for this target only. Set `CRYPTSETUP_ARM64` to the verified Fedora ARM64 cryptsetup binary when the sysroot only contains its libraries.

```bash
./test.sh "$out" arm64
./kernel-config.sh "$seed" > "$out/arm64.config"
./check-handoff.sh "$prepared_linux" "$out/arm64.config"
# Use the isolated recovery output directory for the existing Senemos launcher.
(cd "$launcher_dir" && SENEMOS_SOURCE="$prepared_linux" SENEMOS_CONFIG="$out/arm64.config" SENEMOS_INCREMENTAL=0 ./senemos-derle.sh --image-only)
k="$launcher_dir/.senemos-arm64/latest"
./initramfs.sh "$k" "$out/arm/recovery" "$FONT" "$verified_firmware" "$out/recovery.cpio.zst"
./qemu.sh "$k" "$out/recovery.cpio.zst"
```

On a Fedora development PC with the required utilities and subordinate UID
and GID ranges, run `bash tests/network-session.sh` to check the private
bus, scan requests, DNF check and refusal paths without a real network.

The firmware tree must contain verified Uke CSOT and TM touch images,
QCA6750 WPSS files and WCN6750 hw1.0 board and regulatory files.
The packer checks kernel output digests, module ABI, signature metadata and
dependency resolution. QEMU runs the initramfs with no guest disk or network.
Its headless test does not qualify DSI, physical keys, IIO, touch or USB.

## Controls and access

Volume keys move focus. A short power press selects. Hold power for 750 ms
and release to go back. The header switches language and locks or unlocks
automatic orientation. Keyboard layouts are independent of
the screen language. Show reveals the password for three seconds.

Recovery opens ext4 and single-device Btrfs roots read-only with journal or log replay disabled. Btrfs requires Fedora on the default subvolume and an unambiguous device match. The local account rules extend the Fedora rescue policy in
`../image/rescue-admin-policy.sh`. Only the supported unambiguous Fedora
wheel rule is accepted. Complex sudoers configurations, drop-ins, locked
or expired accounts, unsupported hashes and invalid clocks fail closed.
Five failed attempts impose a 30-second monotonic cooldown.

In the standalone image, USB storage requires physical acceptance bound to the recovery executable,
a touchscreen interaction and an authenticated local administrator. The
development archive contains no acceptance record. MTP exposes only the
home tree. It rejects links, path components and special files. USB Disk
requires a separate warning acknowledgement and exclusive access to the
identified Linux partition. Disconnect and exit tear down the gadget.
The unlocked bootloader remains a separate access path. Authentication
in this interface provides no disk encryption.

### USB access

Choose **Connections → USB** on the tablet. Approve standalone serial
or ADB on the touchscreen. Confirm the Fedora account within two minutes.
Serial can also use the active network administrator after a fresh tap.
Back keeps standalone serial and networking running. Reopen the corresponding
page to stop each service. Locking ends both. USB disconnect ends serial.

Use CDC ACM at 115200 8N1. Standalone serial has a private dynamically sized RAM
workspace, cleared on exit. Run `help` for the Rust commands. The interpreter
supports quoting, escapes, pipelines, redirects and conditional lists. It
handles UTF-8 text up to 64 KiB per stage and 512 bytes per command line.
Use SSH for installed Fedora files, scripts, expansions and external programs.

    diag > snapshot
    cpu | grep policy >> snapshot
    cat snapshot | tee copy | wc -l
    printf '%s\n' beta alpha beta | sort | uniq -c
    ps && free

ADB and MTP + Serial keep their account-home inspection commands.
Disk, account-backed sideload and composite profiles require release acceptance.

Approve the ADB computer fingerprint on the tablet. Choose once or remember
for this account. Use **Trusted computers** to forget a PC or clear a received pair.
ADB supports file transfer under /sdcard with overwrite protection. To send
an image, use ADB to push its detached signature to /sideload.zip.asc,
switch to sideload and run `adb sideload image.zip`. Review the resulting
archive in **Setup → Local ZIP**. Sideload itself only receives the file.

### Xiaomi firmware-only ZIPs

Use **Connections → Fedora / Xiaomi ZIP**. Load one supported Uke ZIP
from a USB drive or use `adb sideload file.zip` and stop sharing. Verify ZIP
checks the archive and all 22 images. The Fedora erase prompt is unavailable
for firmware. Full HyperOS OTA packages and repacked archives are unsupported.

After granting serial access, use the following commands.

```sh
ukerec firmware list
ukerec firmware verify
ukerec firmware status
ukerec firmware audit
ukerec firmware status
```

Wait for completion after each operation. Audit reads the corresponding image
length from each A/B partition. The catalog pins specific file digests. A match
does not establish OEM provenance, region compatibility or rollback eligibility.

To save a verified set for offline use, start an authenticated Fedora file
session after loading the ZIP. If a session predates the upload, stop it first.
Use the exact release from the verification result.

```sh
ukerec files on
ukerec files status
ukerec firmware stage OS3.0.304.0.WOZMIXM CONFIRM
ukerec result
```

The session pins a read-only copy of the upload. Import rechecks its digest
and requested release, then publishes the complete set under
`/var/lib/uke-oem-firmware/<release>`. Existing sets are checked in place.
No archive scripts run. This operation leaves the boot chain, modem,
active firmware profile and slot selection unchanged.

### Clean installation from a fastboot ZIP

**A clean install erases user data.** Back up personal files and verify that an independent
recovery path works first. The other boot slot shares the erased filesystem.
This release recognizes the original 24 December Stable Rawhide KDE Plasma
Bash ext4 single-boot archive (241226-2139). Its trusted SHA-256 is
`bcf6b73e32db3ec831e4def995f527a871c6861005cb35a96d3b5540a9edecd3`.

The Dev Plasma single-boot package dated 271226-0142 has SHA-256
`560edafe0b6c8ff6c508726a9e14ae3cfbdb68701022fc1ecd1254072351e295`.
It replaces super, userdata, dtbo_a, dtbo_b, boot_a and boot_b. Both
slots receive 7.4.0-20. Neither can restore the old Fedora installation.
The two Recovery partitions, partition table and firmware stay unchanged.
This exact archive requires a separate review when its kernel is older.
Other older archives remain blocked. The two release digests and all
image hashes are compiled in. Each target is read back after syncing.

At startup enter the local password and choose **ADB sideload** instead
of the usual unlock button to receive a ZIP in RAM. This skips automatic
Wi-Fi for this session. Compare the host fingerprint on the tablet.
Stop sharing after the transfer, verify the archive and review the local
erase confirmation. ADB cannot confirm a write. For regular ADB access,
enable **Keep ADB on after first sign-in** in Settings → Privacy. This
opens the listener after a successful local login. Return home with the
back arrow and use the ADB badge to stop it. Locking ends access.

1. Stop network and USB sharing. Open **Connections → Fedora / Xiaomi ZIP**.
2. Place a single matching .zip at the root of an ext4, FAT32 or exFAT USB
   partition and select Read USB drive, or choose ADB sideload and run
   `adb sideload fedora-rawhide-kde-plasma-bash-ext4-singb-241226-2139.zip`.
   Compare the ADB fingerprint and approve once. Stop sharing after transfer.
3. Verify ZIP. Recovery checks the entire file in RAM, decompresses the
   pinned members and verifies their hashes. Scripts inside the ZIP never run.
   Discard the RAM copy to leave the installation unchanged.
4. To proceed, acknowledge your backup, authenticate where applicable and
   type the exact erase phrase shown on the tablet. Installation requires
   an unlocked Uke, stock GPT geometry, idle Android OTA state, adequate
   charge and exclusive access. Each write is synced and read back.
   Keep power connected. Only reboot into Fedora after all partition checks pass.

Connect a single ext4 or exFAT USB partition before opening
**USB → Connection → USB tools** or **USB setup**. The mount is private
to that session. Use Backup for full and incremental GnuPG-encrypted archives
of system directories and the selected home, with credential exclusions.
Keep all parts and their ordered SHA-256 manifests. There is no automated
chain restore. SSH backups need an existing known host and noninteractive
Ed25519 user key. The destination is ~/UkeRecovery on the remote computer.
The archive manager inspects and extracts regular ZIP, 7z and tar entries
to a fresh directory. Cache cleanup targets downloaded DNF packages.
Btrfs snapshots require a compatible Btrfs installation and utilities.

## Reset and boot boundaries

`reset-bundle.sh` signs a prepared clean Fedora root for either `keep-files`
or `keep-system`. Both require the matching 64-digit hexadecimal baseline
in `usr/lib/uke/reset-baseline`. The clean snapshot supplies Fedora, Uke and
updates without personal accounts or additional applications. The first
mode restores local account files and home data. The second retains the
clean system. The test exercises directory exchange and reverse exchange.

The receiver accepts a signed bundle over ACM using `send-image.sh` or
scans a single removable FAT, exFAT or ext4 partition for
`/uke-linux/keep-files.uke` and `/uke-linux/keep-system.uke`. The offline
transaction requires a trusted key, a matching system baseline, at least
36% reported charge and room for the bundle and staged root plus reserve.
The exchange backend requires a separately provisioned exchangeable root.
A bare mounted userdata root has no such activation path. The development
archive omits the signing trust anchor and live activation profile.

The locally authorized serial shell accepts `reboot`, `reboot targets` and
`reboot check TARGET`. The USB PC companion uses `ukerec reboot TARGET`.
Use `ukerec services stop` to close network and file sessions first. SSH
cannot request a restart. Active transfers, maintenance, locks and interactive
confirmation screens block the command.

The normal target is `system`. Use `linux` or `fedora` for a verified
userdata installation. The `fastboot` alias enters the bootloader like
`bootloader`. It does not start fastbootd. Both bootloader and `recovery`
require the board's bound reboot-mode driver. Use `poweroff` for shutdown.
The current slot can be named `A` or `B`. Switching slots, booting Android
from mixed layouts, and rescue requests require a trusted
offline adapter for the existing guarded deployment workflow. This image
does not include one. The ordinary updater checks the running Fedora
kernel, selected boot slot, installed bundle and approved rollback state.
Recovery must preserve all those checks.

The host carrier utility accepts only a validated, ramdisk-only v4 header
page and a compressed initramfs. It creates a new unsigned regular file,
without copying Android version claims, signatures or AVB metadata. It
cannot change how the device selects a kernel. A forced built-in initramfs
prevents a ramdisk-only installation from launching this target. Preserve
both recovery backups and the verified rescue path. A signed boot path,
first-slot boot, authentication, touch, USB and return-to-Fedora checks
must precede deployment to the other slot.

### Kernel-selected recovery on A/B devices

The paired Linux 7.4 development path uses the normal forced kernel
configuration. Pass Linux's host `gen_init_cpio` executable as argument
six of `initramfs.sh` to include a console node in the standalone root.
The matching kernel patch and the diskless test launcher are documented
in the Senemos kernel repository under `patches/boot`. The development
kernel uses a test program for normal boot and is unsuitable for a tablet.

The independent interface runs as PID 1. Reboot system requests a hardware
restart. The Fedora RPM supplies the CLI and application for packaging.
Updating the RPM removes the old graphical startup units, key listener,
reboot intercept and service sockets. It does not modify boot or recovery
partitions. Old application copies in the private state directory are inert.

Use `sudo uke-recoveryctl recovery-status` to check the current pair.
`sudo uke-recoveryctl reboot recovery` requires an approved running image,
a matching hash pin in that kernel and the matching recovery ramdisk in
the selected slot. A mismatch cancels the request without scheduling an
alternative boot. The kernel rechecks the ramdisk before selecting /init.
Check `boot_pair_reason` if the pair is unverified. A missing selector requires
a kernel built with the standalone archive. A mismatched ramdisk requires the
matching Recovery image for that slot.

For a production build tree, `standalone-pair.sh prepare` verifies the
application digest and matching module signatures and prepares the archive
and pin before the final Image link. Its verify step checks the final
Image, normal Fedora boot root and pin. The generated carrier still needs
the project's signed deployment and physical acceptance workflow.

### Grafit controls

Choose a scale from 1.5× to 3×, a theme, language and keyboard layout.
A physical keyboard hides the on-screen keyboard and a mouse enables the
pointer. The terminal sends Ctrl, Alt, Esc, Tab and navigation sequences.
Under Settings → Display, enable automatic brightness and choose Auto for rotation.
After local sign-in, brightness uses the dual light sensor when available,
then the front or rear sensor if the dual device is absent. The switch
stays on while waiting for sensors. Moving the slider disables
automatic control. The flashlight switches off at lock, exit or after 60 seconds.

Installations with a Fedora administrator ask for a password by default.
An authenticated administrator can turn this off in Settings. Systems without
an eligible account keep the guest menus. Screen blanking is independent of
the session lock. Choose off, 15, 30, 60 (default), 120 or 300 seconds.
The first tap wakes the display without activating a button. Use
`ukerec display timeout 60`, `ukerec display brightness 50` (5–100) or
`ukerec display brightness auto` for session changes. Automatic rotation uses
the installed sensor services after local login. A nearly flat tablet holds
the last rotation. Check `ukerec display status` for the active light source
and whole lux, and `ukerec diag rotation`
for sensor availability. Settings remain accessible while Wi-Fi runs.
Boot slot changes require ending active services first.

An authenticated administrator session lasts until lock. Passwords are never saved. Persistent settings require an authenticated
session and a healthy persist volume. The file manager opens the identified
Fedora root for writing only after authentication. The worker drops privileges
to the selected user. It confines operations to the user's home and one
eligible USB volume. Backups and copies verify bytes before publication.
Move requires a shared filesystem. Only empty directories can be deleted.
Group changes restore the primary group. Leaving restores read-only inspection.

Choose Repair → Terminal → System repair for a writable Bash shell as
root. Review the warning on the built-in touchscreen and authenticate
with a local Fedora administrator account or use the unlocked startup session. Changes to system
files take effect on disk. Use `exit` to close the shell. Recovery
opens the identified Fedora root privately for writing, then returns to
read-only inspection when the session closes. A read-only encrypted
mapping cannot enter offline repair.

The repair shell has file management capabilities. Boot files, user
homes, raw disks, kernel interfaces and network access are isolated.
Use Read-only inspection to browse /system. The built-in commands are
help, pwd, id, ls, cd, stat, cat and exit.

### Wi-Fi, system downloads, package repair and SSH

Tap **Network** on the home screen and authenticate on the built-in
touchscreen. The UI stays in RAM. Recovery loads the signed wireless
driver stack and runs D-Bus, wpa_supplicant and NetworkManager in a private
view of the installed Fedora root. This requires a supported writable Fedora
installation with working tools, account files, CA certificates and clock.
If no usable administrator or installation is found, Recovery can instead
start Wi-Fi and a temporary SSH account in an isolated RAM root. The menus
skip Fedora login in this mode. Disk repair and installed-user operations
remain unavailable. On the SSH page set a temporary password of at least 12
characters and connect as recovery. This host has a new key on each network
session. Compare the full fingerprint before trusting it. The account gets
the limited Rust shell, without SFTP or access to installed user data.
The worker keeps DNS, DHCP leases, connection timestamps, and observed access
points in session memory. Saved connection profiles in /etc remain available.
No display manager or regular Fedora service manager starts.

- **Wi-Fi** lists signal strength, security, band and saved profiles.
  Tap Scan to refresh. Select the access point, then enter its password
  with either keyboard. Leave the password empty to use a matching saved
  connection. Save network promotes a successful new connection to a
  persistent NetworkManager profile with autoconnect. Otherwise a new
  connection stays in memory. Advanced supports hidden WPA2 networks, saved profile removal, static IPv4, gateway, DNS and DHCP reset. New enterprise profiles are unsupported.
- **GitHub** lists supported system archives in MCC45TR/uke-linux releases.
  Confirm the selected file and size. Recovery verifies the byte count and
  GitHub SHA-256 digest before publishing the file under
  `/var/lib/uke-recovery/downloads/`. Select the same asset to resume a
  partial download. Setup filters release, desktop, shell, filesystem and layout.
  For local ZIP and USB, staging requires a matching .asc signature, an
  independently installed trusted /etc/uke-recovery/images.gpg keyring
  and valid Uke manifest and payload hashes. Verified files are prepared in
  a digest-named directory for host fastboot. Staging does not flash or boot.
- **DNF** is also available under Terminal → CHROOT → DNF recovery.
  Check runs `dnf5 check`. Update upgrades Fedora userspace with package
  signature checks. Repair reinstalls bash, coreutils, rpm and dnf5.
  Both write operations require touchscreen confirmation, a healthy
  battery at 40% or higher and at least 8 GiB available. The service
  runs fixed commands in the isolated root. Kernel, Recovery and boot
  packages are excluded. The interactive shell remains isolated from the
  network. Leave power connected. Locking a long-running job hides names and controls.
  The power key toggles the panel during a locked job. Touch wakes it.
  On completion the session closes if the job was locked.
- **Repair** combines dependency checks and RPM verification of four core
  packages. Kernel recovery checks the running release against the installed
  RPM database and restores vmlinuz from the matching verified linux.img
  after confirmation. A/B boot partitions are untouched.
- **System health** shows measured electrical data, estimated time to full
  during charging and UFS lifetime bands. Run offline e2fsck from here
  on eligible ext4 roots. Repairs require explicit confirmation and use
  preen mode. Keep a current backup before repairing a filesystem.
- **SSH** shows the connection command and Ed25519 host fingerprint.
  Use a trusted Wi-Fi network and compare the fingerprint on the PC.
  Select Password for five minutes to allow the selected Fedora user
  to log in with a password or registered key. Keys only allows 15 minutes
  of access on the current Wi-Fi IPv4 address. Switching closes existing
  connections first. Without a usable key the listener stays off. Locking
  or stopping networking ends temporary access.
  On the Linux PC run `./uke-recovery-pair create` once, then
  `./uke-recovery-pair send` with standalone serial active. To use a preexisting
  Ed25519 public key specify its .pub file after send. Only the public key
  travels over USB. In Connections → SSH compare the full SHA256 fingerprint
  within two minutes. Choose Session only for this network session, Save to
  create ~/.ssh/uke_recovery_keys (0600) without replacing an existing file,
  or Reject. Then start SSH. Use `ssh -i ~/.ssh/uke_recovery_ed25519 user@IP`.
  Session keys take priority until networking stops. To revoke a saved key,
  edit the dedicated file in Fedora.
  Without a session key, Recovery uses the dedicated file if present or
  ~/.ssh/authorized_keys. Root login and forwarding stay disabled.
  Use sftp or scp for file transfers with the same login.

Run `uke-recovery-info --help` in the SSH shell for the available groups.
Try `uke-recovery-info display input wifi power` for a short report or
`uke-recovery-info all` for a full summary. The checks run as the logged-in
user and do not modify the system. Network details can include addresses.
The shell uses the installed Fedora tools. Recovery hides raw storage and
firmware mounts from the session. No system service manager is running.

Root-only diagnostics on the installed Recovery binary include
`--network-status` for cached counts, `--network-scan` for a fresh scan
and `--image-status` for the available system archive count. They do
not print network names, credentials, addresses or SSH fingerprints.

### Installed layout and physical partitions

Open System and disk → Partitioning, or run
`sudo /usr/libexec/uke-recovery/recovery --installation`. Recovery
compares the UFS partition labels and sizes with the mounted Fedora
root. Boot A/B slots alone cannot identify two Linux installations.
When the evidence is incomplete, check the reported status before
planning. Physical partitions lists the device, extent and size of
each entry. The planner uses the detected data area. LinuxOnly keeps
userdata intact when no extra partitions are selected.

To change the GPT,
boot independent Uke Recovery from RAM and authenticate against a
supported unencrypted Fedora installation. Use a separate personal
backup and a working external recovery path. Connect one writable ext4
USB volume. The safety check saves and verifies the original partition
table there. Keep that volume for restoring the original layout.
Review the proposed allocation, enter the displayed phrase and confirm
on the built-in touchscreen. Recovery checks power, device identity,
exclusive access, saved metadata and the current partition table again.
Changes are confined to the original userdata area. The signed
Senemos provision-write-v1 installer uses a separate authorization path.

**Changing the GPT can destroy access to all data in the affected area.**
The operation only updates partition metadata. It does not migrate files,
resize filesystems, format partitions or install operating systems.
Restoring the GPT cannot recover overwritten files.

Health reports local package metadata by channel and shows the system
setup completion time if recorded. Unknown readings stay blank or show a
dash. Diagnostics display and export a bounded, sanitized summary of
journal errors and pstore records. The QR codes contain static help text
and no device identifiers.

The initramfs uses the IIO mount matrix and acceleration directly.
Lock rotation to freeze the current angle.

### Language and encrypted storage

Recovery reads the installed system locale when available. The [catalogs](po/README.md)
cover all Grafit screens in 99 locales. The keyboard layout is independent.

The independent development initramfs can request a LUKS2 passphrase for
an identified Linux partition and inspect the unlocked ext4 root read-only.
It does not convert, rekey or export an encrypted disk. A separate account
password is still required for administrator operations.

### Firmware

`sudo uke-recoveryctl firmware-audit` compares the image-length prefixes
of both sets of 22 Uke firmware partitions against the Global 3.0.304.0
reference. It is read-only. Differences do not indicate which version is
newer. The reference is not an authorization to flash an image.

Save work before using `sudo uke-recoveryctl firmware-update`. This explicit
command asks DNF to download a newer uke-firmware-303040 package. It checks
the Uke signature, device state, available space and single-package plan.
If an upgrade is ready it requests a reboot. The firmware service consumes
the request on boot, checks the same package and transaction again,
installs through DNF without repositories, verifies the installed RPM and
requests a second reboot on success. Ordinary DNF downloads do not request
a restart. A failed attempt leaves evidence in /var/lib/uke-recovery and
does not automatically retry. Inspect the service journal before retrying.
This workflow updates Fedora files. It does not execute third-party
installers or overwrite Xiaomi bootloader, modem or trust firmware.

### Independent Recovery carrier

Recovery is installed independently of the kernel. Kernels with the
`UKE-RECOVERY-ANY-V1` marker accept any zstd Recovery archive after the
vendor ramdisks; earlier kernels accept only the carrier pinned at build
time. Recovery's modules still belong to one kernel release, so the
carrier is composed for the kernel in the target slot:

1. `/usr/share/uke-recovery/runtime.cpio.zst`, built with this package,
   holds the application, libraries, tools, font and module lists.
2. `recovery --compose RELEASE OUT` adds a second zstd archive with the
   signed module closure of `/usr/lib/modules/RELEASE` and the installed
   touch and Wi-Fi firmware, behind a kernel-less Android v4 header.

`--compose` only writes the new file named `OUT`. Writing it to a Recovery
partition is left to the installer, which verifies its own readback.

### Recovery log

Recovery keeps its own log on the `persist` partition in
`uke-linux-recovery/logs/recovery.log`. It creates the two directories
(mode 0700) and the file (mode 0600, exactly 1 MiB) on first use. Only the Recovery directory
is used on `persist`. The file holds eight 128 KiB slots, one
per Recovery boot; a new boot replaces only the oldest slot.

Events are kept in memory and written at a few points only: before
the display modules load, after all modules load, at the first frame
or a display failure, when the interface ends, and before a restart
chosen from the menu. Identical consecutive events are counted instead
of repeated, and a full slot records how many further events were not
kept. A display failure adds the per-card modeset result, DRM connector
state, backlight state, pending driver probes and up to 80 display or
error kernel lines. Lines that mention serial numbers, keys, tokens,
network names or the kernel command line are left out.

If the interface has not drawn its first frame 90 seconds after Recovery
starts, a watchdog records the current step, the display state and the
kernel log tail, then restarts to Fedora. A write that cannot reach
`persist` yet, for example a failed mount, is retried at the next step.

`persist` is mounted read-write only for the duration of each write, with
`nosuid,nodev,noexec,noatime,errors=remount-ro`, and unmounted straight after.
Recovery writes only to a clean ext4 file system, or to one whose pending
journal comes from its own interrupted write. Any refusal is shown in the
kernel log and stops logging for that boot; it never stops Recovery.

Read the log from Fedora as root. Fedora keeps `persist` mounted read-only:

```bash
sudo uke-recoveryctl recovery-log
```

## Parallel services and command access

After allowing the serial shell on the tablet, use `ukerec help`. The same
client is installed for the selected Fedora user in Recovery SSH. The local
control socket checks the peer UID and accepts commands only for a live
session. Locking the panel ends access. Services can also be inspected from
Connections → Services. Use `mfetch` in the serial shell for a device overview.

Start with `ukerec wifi on`, then `ukerec wifi list`. Select an index with
`ukerec wifi connect INDEX`. For an unsaved network supply the passphrase
as the next argument in the non-echoing serial shell. Use `save` in place of
`connect` to store a profile. In SSH use `--stdin` as the last argument
and feed one line from a private source. Keep secrets out of shell history.
Check `ukerec jobs` and `ukerec result` for asynchronous work.

Use `ukerec files on` to start with networking disabled. `ukerec wifi on`
enables networking in that session. `ukerec wifi off` disconnects SSH and
keeps the file session alive. Use `ukerec services stop` when finished.
Use `ukerec wifi profiles` to obtain profile UUIDs before changing DHCP,
static addresses or saved connections. A profile change affects Fedora.

The file manager has a separate channel while networking is running.
`ukerec files ls home` operates on that account. Serial shell paths still
refer to temporary RAM. USB backup needs a supported drive when starting
the network session. Full and incremental backups require a passphrase.
Signed system package maintenance excludes the kernel, boot and Recovery.
Disk layout changes, erasure and USB authorization still use the panel.


### Recovery 3.14.0

The Online tab checks the selected Fedora profile, network and repository availability. It compares the newest advertised kernel against the running version. The check never formats a mounted system. The tablet asks for a username only for Plasma Mobile. Password creation, disk activation and the final reboot require a separate installation stage.

The RAM viewer reads manifest and Fastboot targets from local ZIPs up to 3 GiB. This inspection never authorizes writes. Only the independently pinned installation profile can enter the existing write flow.

### Recovery 3.13.0

After local sign-in, Recovery can reconnect to a recent saved network. The display shows installation age using a verified PMIC time anchor and uses the active USB data connection to distinguish PC charging. File lists and size controls follow touch input. The Fastboot preview includes system and desktop selections.

### Recovery 3.12.0

All 99 languages now cover the full screen catalog, including lock-screen
dates, installation warnings, diagnostic summaries and error help. The
renderer shares glyphs between labels and keeps shaped words intact when
wrapping help text. Commands, file names and raw log output keep their
original spelling.

### Recovery 3.11.0

- [Manage USB partitions](DISKS.md) from the disk map. Review the physical
  drive and sector range before confirming any write.
- [Back up an A/B boot image](RAW.md) to encrypted storage, verify the
  saved data or export a new unencrypted file.
- [Adjust the RAM terminal and ZRAM](MEMORY.md) for this boot. The
  performance panel includes memory pressure and swap controls.
- Localized main tiles include their descriptions. The Arabic, Hebrew,
  Persian and Uyghur interfaces use right-to-left navigation on the home
  screen and section cards. Missing messages fall back to English.

### Recovery 3.10.1

- Keep temporary NetworkManager state separate from the installed Fedora system.

### Recovery 3.10.0

The Grafit panel retains its navigation and touch confirmation flow. Open
System and disk for the new disk map and performance charts. The map separates
free regions and existing GPT extents. Use the arrows for very small regions.
The internal layout opens the dedicated provisioning planner. For idle
removable USB disks, select a free region, set the size in MiB and review
the exact operation. Only creating a Linux data entry and undoing the most
recent unused creation can write the table. Check the selected device
before confirming. A GPT snapshot in RAM is lost when Recovery exits.

The performance view samples the kernel's RAM, swap, ZRAM, processor,
disk and network counters every one, two or five seconds while visible.
The first sample establishes the reference. Disk rates cover whole sd
devices. Network rates combine receive and transmit traffic except loopback.

In Repair, open Check system and Fedora repair center. Select one of
18 reports. The RPM database, SELinux, fstab, desktop and permissions
tools offer an additional explicit review before applying a repair.
Service, network, package and boot chain reports are diagnostic.
Use Fedora packages for signed DNF transactions. A terminal session,
including writable chroot access, requires local authorization. See
[Shell](SHELL.md) for available commands and their execution environments.

On supported pages use the status bar camera, Quick settings or Power +
Volume Down to save a PNG in the authenticated user's home folder.
The serial console and network can stay connected. Disconnect USB storage
and finish any pending transfer first. A healthy battery with at least
40 percent charge is required. Input pages and terminals are excluded.
Check the screen for personal data before saving.

Screen blanking leaves an authorized serial session active. A deliberate
lock closes remote access. After local sign-in, anyone holding the device
can swipe to unlock until reboot. Recovery checks the account again without
storing its password. Reboot to end that access.

Display preferences, scale, rotation, theme, accent, language, keyboard
layout and lock choices use a validated 96-byte record in
`persist/uke-linux-recovery/settings.bin`. Only the local authenticated
administrator can save these choices. The Recovery log and preferences
share an exclusive mount interval and release the filesystem after use.
Unsafe links, unsupported values, insufficient space and invalid checksums
are rejected. The legacy Fedora file is read only as a fallback. No
passwords, server addresses, selected files or live grants are saved.

### Recovery 3.22.2

Automatic synchronization defers safely during kernel staging.

### Recovery 3.22.1

Recovery can read the current A/B status while holding off kernel writes.
The two runtime updates still run under a single exclusive Recovery transaction.

### Recovery 3.22.0

After both slots have a V1 first stage, updating the signed Fedora
`uke-recoveryctl` package updates the Recovery application, shell, tools,
libraries and network environment on both slots. The slots can run different
Senemos releases. Each keeps its own boot archive, firmware and modules.
Older archives require the normal signed A/B transition once per slot.

Run `sudo uke-recoveryctl recovery-plan` for a read-only check. The package
schedules synchronization after installation and once after each boot.
To retry use `sudo uke-recoveryctl recovery-update`. Both partitions are
checked before writing. The inactive slot is written and verified first.
The sync leaves the boot selection unchanged. Interruptions can be retried.
At boot the first stage verifies the COPR signature, package identity and
runtime digest before switching to the updated files. If the runtime is
missing, incomplete or invalid, the embedded environment remains available.

### Recovery 3.21.0

ADB, the file service, the RAM terminal and Wi-Fi can run together. Opening
ADB first starts the file service with Wi-Fi off unless reconnect is enabled.
The same USB controller switches from serial to ADB on local approval.
Sideload uses RAM and keeps Wi-Fi connected during transfer and verification.
Only a confirmed clean installation takes the installed volume offline.

### Recovery 3.20.0

Swipe up on Quick settings to close it. Drag sideways on the brightness slider to adjust it. The local RAM shell can run alongside Wi-Fi, SSH, serial, file transfers and the regular ADB listener. Its directory and input are private. Closing the terminal leaves other services running. Tools that need exclusive access to the Fedora volume still require a free volume.

### Recovery 3.19.0

Touchscreen motion is grouped by frame and the lock screen and shade reuse rendered layers. The login screen offers direct ADB sideload. Privacy settings offer ADB after login, disabled by default. USB host approval is still required. The exact December 27 Dev Plasma archive has a six-partition verification and clean install path.

### Recovery 3.18.0

Pull down the status bar for Quick settings and running tasks. Select a supported panel refresh rate or save a screenshot with the camera button or Power + Volume Down. The file manager keeps view controls in Settings. After the first successful sign-in, swipe to unlock until reboot.

### Recovery 3.17.0

Automatic rotation now matches the native panel orientation in all four
positions. The touch keyboard highlights the pressed key and shows a brief
preview above it, including when typing passwords. Locking, blanking or
leaving the keyboard clears the preview.

### Recovery 3.16.0

Automatic brightness can use a single available light sensor, remembers the
switch and resumes on wake. Automatic rotation also works on tilted stands
and waits for touch release before changing orientation.

### Recovery 3.15.2

If the first frame stalls, Recovery gives display diagnostics two seconds before continuing its restart checks. An early startup error stays on the local console for eight seconds when the console is available. A frame that arrives during diagnostics cancels the pending restart.

### Recovery 3.15.1

On a supported tablet, a missing model or a failed early mount now requests a normal restart before any user volume is opened. The diagnostic includes numeric bootconfig status only.

### Recovery 3.15.0

On a fresh Plasma Mobile image marked for enrollment, use the tablet touchscreen in Recovery to choose a local name and enter the password twice before the first Fedora login. Start Fedora to finish creating the account. Recovery stores only a salted yescrypt verifier. Existing users, unmarked roots and remote sessions cannot use this flow.

USB sessions now advertise USB 3.2 Gen 2 where supported. The cable, host port and controller determine the negotiated speed. ADB sideload negotiates up to 64 KiB per payload and accepts one optional zero-length packet after a packet-aligned transfer. The host still needs local authorization. Uploading a ZIP does not grant permission to write partitions.

# Recovery 3.22.1 command guide

On the installed tablet, use `sudo uke-recoveryctl recovery-plan` to inspect
both Recovery partitions without writing. Updating the signed
`uke-recoveryctl` package schedules both slots. Use
`sudo uke-recoveryctl recovery-update` to retry immediately and
`journalctl -u uke-recovery-sync.service` to see the result.
`pending_bootstrap` means at least one boot archive needs a one-time
runtime-capable first stage. Both partitions stay untouched in that case.

Use `ukerec display hz` for the panel's current rate and available modes.
Choose a listed mode with e.g. `ukerec display hz 90`. Changes last until
reboot. `ukerec display status` includes the current rate, space used and
total storage in decimal GB.

After local login, use `ukerec display rotate auto` and
`ukerec display brightness auto`. Check `ukerec display status` for
`ambient=dual|front|rear|waiting|off` and the latest reading in whole lux.
`lux=unknown` means no valid reading yet. Use `ukerec diag rotation`
for orientation diagnostics. A numeric brightness sets manual mode.

The local display also provides [USB partition editing](DISKS.md), [encrypted raw backups](RAW.md) and [memory controls](MEMORY.md). These controls do not add remote commands.

Authorize the serial connection on the tablet or sign in over SSH with
your installed Fedora account. Run `ukerec help`, `ukerec help partition`
or `ukerec capabilities` first. On a Linux PC, compile the companion in
this directory with `rustc --edition=2021 -O ukerec.rs` and use
`./ukerec` while the ACM port is free. The companion requires client.rs
and pc_transfer.rs at build time. The installed Fedora client uses the
Recovery socket and reports its own version outside Recovery.

## Inspect a failed boot

```sh
ukerec status --json
ukerec doctor
ukerec boot status
ukerec boot verify
ukerec wait tools
ukerec boot timeline
ukerec boot history
ukerec boot reason
ukerec boot panic
```

The current slot comes from boot parameters and the next slot from the UFS
boot LUN. List both Android boot headers and detected Linux banners with
`boot list` or `kernel compare`. The Recovery header version describes
the carrier. `boot verify` additionally checks the kernel's Recovery
digest, DTBO structure and current module observations. It cannot prove
that Fedora will boot. `doctor --deep` adds storage log events to these
checks. Each of these scans queues one read-only job. Read it with
`ukerec wait tools`. Recovery history uses prior records already available
at log initialization. The live timeline starts at Recovery entry.
See [Offline Fedora tools](RESCUE.md) for Fedora boot logs and repairs.

Only a serial session can request `boot rollback --dry-run`. It requires
a known current slot and a verified alternate target from the offline
boot helper. Stop network services first. `boot rollback CONFIRM` also
requires physical approval and rechecks the target before switching.
If the helper is absent or rejects the target, rollback is unavailable.

## Storage and partitioning

```sh
ukerec disk list
ukerec disk health
ukerec disk errors
ukerec disk gpt verify
ukerec partition list
ukerec partition map /dev/sdX
ukerec partition free /dev/sdX
ukerec partition verify /dev/sdX
```

Use the whole disk reported by the tablet. To plan changes inside the
original userdata region, `ukerec partition internal` opens the existing
local [partition planner](README.md#installed-layout-and-physical-partitions)
after serial login with network services closed. It cannot apply a plan.
Use the touchscreen for backup verification, authorization and execution.

**Changing partition metadata can make data inaccessible.** Keep an
independent backup. For an existing removable USB GPT disk, start Wi-Fi
and SSH first, then attach the disk. Leave the disk unmounted. Use only
free space reported by the map. START and SIZE are positive integers in
MiB. These templates are previews.

```text
ukerec partition create DISK START SIZE --dry-run
ukerec partition delete DISK NUMBER --dry-run
```

After reviewing the exact disk and range, replace the final flag with
`CONFIRM` within 120 seconds. Read the tablet prompt, then approve it on
the touchscreen within 45 seconds. Check `ukerec result` and verify the
GPT again. Recovery requires a healthy battery at 40% or higher and checks
disk identity, activity, kernel partitions and both GPT copies again.
Delete only undoes the last untouched creation from the same session.
If a write or rescan fails, stop and inspect both copies before reuse.
There is no implicit format, file migration, filesystem resize or erase.

## Files and backups

Start `ukerec files on` offline, or use an authenticated network session.
Use `ukerec wait network` to check startup. Examples follow.

```sh
ukerec files find home notes
ukerec wait files
ukerec files hash home/notes.txt
ukerec wait files
ukerec backup estimate
ukerec wait network
ukerec backup generations
ukerec wait network
ukerec backup verify
ukerec wait network
```

Use the PC companion for `files pull home/notes.txt notes-copy.txt` and
`files push notes.txt home/notes-copy.txt`. Transfers stream in chunks and are capped at 32 GiB per file. Prefer SSH for large images.
The destination must support anonymous temporary files. The final file
appears only after digest verification and existing names are preserved.

For backups, attach the USB drive before starting the backup service.
Use an existing generation ID. Supply one passphrase through a private
pipe ending in `--stdin` on SSH or the PC companion. Keep it out of shell
history and command arguments. Wait for each job before starting another.

```text
ukerec backup verify ID
ukerec backup browse ID --stdin
ukerec backup diff ID OTHER_ID --stdin
ukerec backup restore-file ID Documents/file.txt home/restored.txt CONFIRM --stdin
ukerec backup resume --stdin
```

Verification compares the locally recorded chain, manifest and encrypted
file hashes. Browse, compare and restore operate on regular home files in
the selected generation of the current USB chain. Incremental generations
contain changes only. Restore creates a new file. Resume verifies the
committed chain and starts a new incremental from its saved inventory.

## Hardware and logs

Run `ukerec test all` for observations or select touch, buttons, pen,
keyboard, display, sensors, rotation, usb or charging. For input, run the
command, exercise the device and repeat within 15 seconds. Only event
counts and peak slot/pressure values are retained. Zero events are
inconclusive. The display test uses taps to advance through five colors.
Test all leaves the screen usable and does not launch the color sequence.

`ukerec dmesg`, `pstore`, `modules failed`, `drivers missing`,
`firmware missing`, `dt info` and `kernel config` read bounded observations
when available. Driver and firmware results depend on retained kernel
messages. Keep raw diagnostics private. Use `ukerec report export` to
capture selected aggregate fields, then `ukerec report diff` to compare.
The PC companion accepts `./ukerec report export report.tar` to create
a private archive with a single summary.txt member.

`watch thermal`, `watch power`, `watch jobs` and `dmesg --follow` accept
a sample count from 1 to 12, default 5. The wait IDs are files, network,
firmware and tools. Wait again if the result is still running.
`cancel files` requests cancellation of the current file job.
The serial console supports Tab after `ukerec ` and arrow history for
a small allowlist of non-sensitive commands. History ends with the session.

## Additional tools in 3.8.0

See [the Rust shell](SHELL.md), [hardware and storage diagnostics](DIAGNOSTICS.md),
[local file tools](FILETOOLS.md) and [offline Fedora maintenance](RESCUE.md).
The authenticated serial workspace uses available memory on demand. It
reserves the greater of 1 GiB and one eighth of available RAM when opened.
Check actual capacity with df -h. The limited guest environment is separate.

In an installed Fedora account over Recovery SSH, run `ukerec linux list`
to check the tools installed on this system. For example, `ukerec linux htop`
or `ukerec linux tar -tf backup.tar` runs the installed utility as your user.
This client drops the ability to gain privileges on exec. Missing binaries
remain unavailable. Filesystem and device permissions still apply.

`ukerec network dns-test HOST` uses the Fedora resolver. To measure download
speed over HTTPS, supply your own trusted small file URL to
`ukerec network speedtest URL`. The request is explicit, discards content
and is limited to 16 MiB and 25 seconds. No periodic probes are scheduled.
Use `ukerec wifi reconnect INDEX` with a saved entry from `ukerec wifi list`.
For a network reset, close SSH, keep the authorized serial session and use
`ukerec network reset CONFIRM`. The reset cycles networking and preserves
saved profiles. Check the result with `ukerec wait network`.

## Wireless transfers from the Linux PC

Open Connections and allow SSH for the installed Fedora account. Tap the
connection card to reveal the SFTP example. The guest account has no SFTP.
Use the following PC companion commands without a serial connection.

```sh
ukerec lan help
ukerec lan sftp user@192.168.1.25
ukerec lan pull user@192.168.1.25 Downloads/file.zip .
ukerec lan push user@192.168.1.25 ./file.zip Downloads
ukerec lan mount smb://nas/Shared
ukerec lan unmount smb://nas/Shared
```

Compare the SSH fingerprint with the tablet before admitting a new host.
Use reget or reput in SFTP to resume a known partial file. Pull and push
use rsync, require a known host, retain partial data and skip existing
files. Relative remote paths refer to the account's home. Mount and
unmount use the PC's installed GIO backends for SMB, DAV over TLS and NFS.
Passwords are entered into the system client. No web control is provided.

Run `ukerec install check dev gnome bash` and then `ukerec result` with a connected Wi-Fi session. Accepted options are `stable|dev`, `plasma|gnome|mobile` and `bash|fish|zsh`. This checks availability for the default Rawhide profile without mounting, formatting, or installing. No password is accepted. `E_OLDER` shows the repository and running versions. `E_ROOT_ACTIVE` prevents replacing the root used by the current session.

`ukerec usb speed` reports the current USB device state and negotiated and maximum speeds separately. Only the current speed represents the active link. Check the PC's USB topology for its bit rate. ADB sideload and MTP can fall back to high or full speed.

# Offline Fedora tools

Use the local administrator prompt, then run `ukerec files on` to start a
session with networking disabled. Run `ukerec wait network` and then
`ukerec result` after queued work. Use
`ukerec services stop` when finished. These operations use the installed
Fedora tools in the isolated worker. A guest session cannot access them.

| Command | Scope |
| --- | --- |
| `ukerec journal last` | Up to 24 entries from the latest boot stored in the persistent Fedora journal. |
| `ukerec journal errors` | Entries from that boot at error priority or higher. |
| `ukerec journal failed` | System manager start failures and failed units, selected by systemd message IDs. |
| `ukerec journal boot -1` | The boot immediately before the latest stored Fedora boot. |
| `ukerec journal kernel` | Kernel messages from the latest stored boot. |
| `ukerec journal priority error` | Same priority filter as `journal errors`. |
| `ukerec systemctl failed` | The latest stored failures from `journal failed`. |
| `ukerec systemctl status` | Read the default boot target from installed unit files. |
| `ukerec systemctl list-units` | Installed service files and their enablement states, limited to the last 24 rows. Live service state is unavailable offline. |
| `ukerec rpm history` | Up to 24 DNF transactions with time, status, package count and actions. Command lines are omitted. |
| `ukerec rpm broken` | Run DNF's installed package check with plug-ins and repositories disabled. |
| `ukerec dnf history`, `ukerec dnf check` | The same offline history and dependency reports as `rpm history` and `rpm broken`. |
| `ukerec rpm list` | Query installed RPM versions and display the last 24 lines. |
| `ukerec rpm verify` | Verify installed files with package scripts, plug-ins and dependency checks disabled. Report the last 24 lines. A 90-second limit applies to both RPM reports. A timeout leaves verification incomplete. |
| `ukerec disk usage` | Free space and standard top-level directory sizes, largest first. |
| `ukerec disk check` | Read the mounted filesystem's ext4 or single-device Btrfs error counters. Use the Disk screen for an unmounted ext4 check. |
| `ukerec disk cleanup --dry-run` | Estimate DNF cache size, including metadata. No files are removed. |

Keep journal output private. Recovery masks common credential markers.
Other application messages can still contain personal information.

## Repairs

Run `ukerec repair NAME --dry-run` to inspect the plan. To apply it, use
`ukerec repair NAME CONFIRM` and review the request on the tablet. Recovery
checks battery health, free space, inodes and pending offline updates. An
active SSH listener closes before work begins. Keep the tablet powered
until the result appears.

- `rpmdb` rebuilds a private copy of the Fedora SQLite database. Recovery
  verifies the database and compares the complete package inventory before
  exchanging directories. The original remains in
  `/usr/lib/sysimage/rpm.uke-before` after success. If staging fails before
  the exchange, that path may hold an incomplete copy. Recovery refuses to
  overwrite it or to process pending SQLite writes.
- `selinux` requests relabeling on the next enforcing Fedora boot. Allow
  extra boot time.
- `fstab` corrects a mismatched Uke root partition label or filesystem
  type. It requires one recognized root entry and retains the original file
  at `/etc/fstab.uke-before`. Other mount entries stay unchanged.
- `desktop` recreates missing display manager and graphical target links
  when one supported display manager is installed. It preserves existing
  masks and refuses conflicting links.
- `permissions` restricts root-owned NetworkManager `.nmconnection` files
  with modes 0644, 0640 or 0604 to 0600. Networking must be disabled.
  Recovery refuses links, group or public write access and unexpected
  modes. The report omits profile names and contents. Changes apply per
  file. After an interruption, repeat the inspection before continuing.

The following repairs support `--dry-run` only. Recovery rejects `CONFIRM`
for these plans.

| Name | Inspection |
| --- | --- |
| `systemd` | Show invalid and masked units for review. Masks may be intentional. |
| `network` | Check installed network service files and their enablement. |
| `packages` | Run the offline DNF dependency check. No install or removal takes place. |
| `initramfs` | Check installed kernel and module metadata for the running release. Use the verified signed kernel and Recovery pairing procedure for any replacement. |
| `bootloader` | Report the slot hint and internal boot and Recovery partition label counts from sysfs. This cannot establish image integrity. Bootloader, slot selection and partitions remain untouched. |

## Encrypted storage

`ukerec luks status` reports the detected mapping. `ukerec luks unlock` can
only request the local unlock screen. Enter the passphrase on the tablet.
If a console session is unavailable while locked, open that screen directly
in Recovery. The LUKS2 mapping remains read-only.

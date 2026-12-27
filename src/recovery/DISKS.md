# Partition manager

Open **System and disk → Partition manager** in a local administrator
session. Close transfers, file sharing, network and serial access first.
Use a disposable removable USB drive with a verified GPT. Keep an
independent copy of any important data. The internal UFS map is read-only.
**Internal layout** opens the separate provisioning planner.

Use the arrows to select a disk. Tap the map or use the lower arrows to
select a partition or unallocated space. **GPT tools** checks alignment,
saves a single GPT snapshot in RAM and compares it with the current table
on the same attachment. This snapshot contains no file data and disappears
on exit.

| Action | Effect |
| --- | --- |
| Create | Select unallocated space, set the start and size in whole MiB, then create a Linux data entry. Existing bytes remain in the range. |
| Name | Set a GPT name of up to 36 ASCII letters, digits, dots, hyphens or underscores. Filesystem labels stay unchanged. |
| Grow | Increase the total partition size into adjacent free space while keeping its aligned start fixed. The filesystem keeps its original size. |
| Delete | Remove one GPT entry. This can make all its files inaccessible. It does not securely erase them. |
| Undo | Reverse the last verified GPT edit while the same disk, layout and write counters remain unchanged. |
| ext4 | Format the last untouched creation only. The partition must be 32–256 MiB and every byte must read as zero. Starting this operation consumes Undo. |

Only unprotected Linux data entries can be edited. Review the device,
attachment number, partition number and exact sector range before touching
**Touch to apply**. The confirmation window opens after two seconds and
expires at 45 seconds. Leave the drive connected until verification ends.
The battery must be healthy and at least 40% charged.

Recovery checks both GPT copies, the kernel partition map and exclusive
disk access. If a write or rescan fails, stop using the disk and inspect
it before trying another operation. Reconnecting a drive invalidates the
previous preview, comparison and undo record.

For ext4, Recovery builds and checks a private filesystem image in RAM.
It writes only within the approved partition, flushes the disk and checks
every byte against the image. A failed format can leave an incomplete
filesystem. Moving partitions, shrinking filesystems, restoring arbitrary
tables and formatting existing data are unsupported. The remote command
interface retains its narrower [command set](COMMANDS.md).

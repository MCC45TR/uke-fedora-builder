# Recovery diagnostics

Authorize a session on the tablet. Use `ukerec help inspect` for Linux
queries and `ukerec help partition` for GPT inspection. When a command
reports that a scan was queued, run `ukerec wait tools` before starting
another scan. The serial shell also accepts the Linux queries directly
and waits up to five samples for queued results. Examples follow.

```sh
ukerec inspect ps aux
ukerec wait tools
ukerec inspect free -h
ukerec dmesg -T --level err,warn
ukerec dmesg -w 3
ukerec wifi diagnostics
ukerec ufs gear
ukerec wait tools
```

## Linux queries

These Rust commands read bounded snapshots. They implement the forms below.
The serial shell can pipe, filter and redirect their output in its own RAM
workspace. Keep the results private. Process names, local addresses, routes
and filtered kernel messages can still describe the running environment.

| Query after `ukerec inspect` | Result and limits |
| --- | --- |
| `top`, `htop`, `ps aux`, `pidstat`, `pstree` | CPU share averaged over each process lifetime, ticks, threads and resident KiB, or a parent tree. The two top views rank up to 40 processes. No interactive controls, arguments or environments. |
| `pgrep NAME`, `pidof NAME` | Literal substring or exact match against the short process name. |
| `lsof`, `lsof -p PID`, `fuser /dev/NAME` | Descriptor numbers and categories. A device query matches exact descriptor targets. Paths stay private. No process signals. |
| `free -h`, `vmstat`, `mpstat`, `iostat` | Memory, VM counters, per-CPU time shares and disk totals. Counters accumulate since boot. |
| `lsmod`, `modinfo NAME`, `lscpu` | Loaded modules, live sysfs metadata and CPU topology. No module loading or offline file inspection. |
| `lsusb -t`, `lspci`, `lsinput`, `sensors`, `rfkill list` | USB topology, PCI and input classes, temperatures and radio blocks. No USB serial numbers or radio changes. |
| `evtest` | Run twice within 15 seconds while exercising the controls. Reports aggregate Recovery input counters. No key values, coordinates or exclusive device grab. |
| `ip addr`, `ip route`, `ip neigh`, `ss`, `netstat` | Local IPv4 addresses, routes, neighbor flags, TCP/UDP local ports and hexadecimal states. Peer and hardware addresses are omitted. |
| `lsblk -f`, `blkid [DEVICE]`, `findmnt` | Mounted filesystem types and selected mount points. Signature checks are limited to the independently identified Fedora root. A question mark means unknown. UUIDs and personal paths are omitted. |
| `fdisk -l [DISK]`, `parted [DISK] print`, `blockdev --getsize64 DEVICE` | Kernel extents in 512-byte units, or verified GPT extents in device LBAs when a disk is named. The last query reports bytes. |

Use `ukerec dmesg` directly. `-T` estimates UTC timestamps from boot time.
Suspend or clock corrections can affect the estimate. `--level` accepts
comma-separated priorities from emerg through debug, or 0 through 7.
Use `-w [COUNT]` or `--follow [COUNT]` separately for 1 to 12 samples.
The client compares successive filtered tails. Rapid output can roll off.

## Hardware observations

| Command after `ukerec` | Source |
| --- | --- |
| `cpu cores`, `cpu frequencies`, `cpu governor`, `gpu status`, `gpu frequencies`, `ram status` | CPU topology and policies in kHz, GPU devfreq in Hz and kernel memory counters. |
| `ufs health`, `ufs gear` | UFS health descriptor and current host power information. |
| `battery health`, `battery cycles`, `battery temperature`, `charging protocol` | Battery manager readings with a stable source epoch. USB type identifies the reported protocol. Electrical readings use microvolts and microamps. |
| `display panel`, `display refresh-rate`, `touch firmware` | DRM and panel status, Recovery's configured mode and packaged touch firmware presence. Mode refresh is nominal. The inventory cannot prove which firmware is running. |
| `audio status`, `bluetooth status`, `dsp status` | ALSA endpoints, Bluetooth controller and rfkill state, remote processor status. |
| `wifi firmware`, `wifi signal`, `wifi diagnostics`, `network test` | Firmware inventory, wireless driver counters when exported, link and default route. The passive test sends no packets and cannot confirm Internet access. |
| `regulators list`, `clocks list`, `thermal zones` | Exported regulator metadata, clock names if debugfs is already available and thermal zones in millidegrees Celsius. |

Missing observations can indicate an absent Recovery driver or an
unavailable interface. These queries leave power policy and hardware
ownership unchanged.

## Checked partition previews

Select a supported whole disk from `ukerec partition list`. Replace
`/dev/sdX` with its actual name. `scan` checks up to 16 disks. For a single
disk, add its name. The following commands never write partition metadata.

```sh
ukerec partition scan
ukerec wait tools
ukerec partition visualize /dev/sdX
ukerec partition align-check /dev/sdX
ukerec partition export /dev/sdX > layout.txt
ukerec partition backup-gpt /dev/sdX
ukerec partition compare /dev/sdX
ukerec partition restore-gpt /dev/sdX --dry-run
ukerec partition import /dev/sdX --dry-run
```

Both GPT copies must pass the existing geometry, entry and checksum checks.
The visual map uses 64 cells. Alignment reports the start and the exclusive
end against 1 MiB boundaries. Export contains extent numbers, sizes and
geometry only. It cannot restore a disk. `backup-gpt` replaces a single
checked snapshot in Recovery session memory. Keep a separate durable
backup. Compare, import and restore previews require the same disk,
attachment sequence, GUID, usable range and entry count. They do not
accept external files or repair a corrupt GPT.

For an idle, writable, removable USB Linux data partition, these examples
preview the geometry or data-loss scope. Replace NUMBER with the partition
index and SIZE_MiB with the new total size.

```sh
ukerec partition resize /dev/sdX NUMBER SIZE_MiB --dry-run
ukerec partition format /dev/sdX NUMBER ext4 --dry-run
```

Resize checks contiguous space and rejects shrinking. Format accepts
`ext4` or `btrfs`. Neither operation validates filesystem feasibility,
resizes a filesystem, formats media or accepts confirmation. Internal
UFS remains read-only in this interface.

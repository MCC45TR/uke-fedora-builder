// SPDX-License-Identifier: MIT
//! Inspect Uke UFS and USB GPTs. Only removable USB disks can be changed.
//! Keep the reviewed preimage and the most recent undo record in PID 1.
use std::{
    collections::BTreeSet,
    fs::{self, File, OpenOptions},
    io::{self, Result},
    os::{
        fd::AsRawFd,
        unix::fs::{FileExt, FileTypeExt, MetadataExt, OpenOptionsExt},
    },
    path::{Path, PathBuf},
    sync::Mutex,
    time::{Duration, Instant},
};

pub const HELP: &str = "ukerec partition list | internal (local planner) | map DISK | free DISK | verify DISK
ukerec disk gpt verify DISK
ukerec partition scan [DISK] | align-check DISK | visualize DISK | export DISK
ukerec partition backup-gpt DISK | compare DISK
ukerec partition restore-gpt DISK --dry-run | import DISK --dry-run
ukerec partition resize DISK NUMBER SIZE_MiB --dry-run | format DISK NUMBER ext4|btrfs --dry-run
These previews never apply changes. One checked GPT snapshot stays in Recovery RAM.
Export is a redacted text report. Import previews use the RAM snapshot only.
ukerec partition create DISK START_MiB SIZE_MiB --dry-run
ukerec partition delete DISK NUMBER --dry-run
DISK is /dev/sdX. UFS is read-only. Changes require an idle removable USB GPT disk.
For SSH, attach USB after starting Wi-Fi. Close file sharing before editing the GPT.
For create/delete only, repeat with CONFIRM within 120 seconds and approve on the tablet.
CLI delete can only undo the latest unused partition created here. For additional USB edits use the local Partition manager.";

const MIB: u64 = 1 << 20;
const TABLE: u64 = 128 * 128;
const UFS: &str = "/sys/devices/platform/soc/1d84000.ufshc";
const LINUX_DATA: [u8; 16] = [
    0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4,
];

unsafe extern "C" {
    fn ioctl(fd: i32, request: usize, ...) -> i32;
    fn getrandom(buf: *mut u8, size: usize, flags: u32) -> isize;
}
#[link(name = "z")]
unsafe extern "C" {
    fn crc32(crc: usize, bytes: *const u8, len: u32) -> usize;
}

fn check(ok: bool, msg: &'static str) -> Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::Error::other(msg))
    }
}

fn number(s: &str) -> Result<u64> {
    s.parse::<u64>()
        .ok()
        .filter(|v| v.to_string() == s)
        .ok_or_else(|| io::Error::other("Expected a decimal integer"))
}

fn attr(path: &Path, key: &str) -> Result<String> {
    Ok(fs::read_to_string(path.join(key))?.trim().to_owned())
}

pub(crate) fn checksum(data: &[u8]) -> u32 {
    // Inputs are bounded to one GPT sector or the 16 KiB entry array.
    unsafe { crc32(0, data.as_ptr(), data.len() as u32) as u32 }
}

fn word(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}
fn wide(b: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(b[at..at + 8].try_into().unwrap())
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Disk {
    node: String,
    sys: PathBuf,
    seq: u64,
    bytes: u64,
    sector: u64,
    usb: bool,
}

fn disk_name(node: &str) -> Result<&str> {
    check(
        node.strip_prefix("/dev/sd").is_some_and(|s| {
            (1..=3).contains(&s.len()) && s.bytes().all(|x| x.is_ascii_lowercase())
        }),
        "Select a whole /dev/sdX disk",
    )?;
    Ok(&node[5..])
}

fn usb_storage(sys: &Path) -> bool {
    sys.ancestors().any(|p| {
        p.join("subsystem")
            .canonicalize()
            .is_ok_and(|v| v == Path::new("/sys/bus/usb"))
            && p.join("driver").canonicalize().is_ok_and(|v| {
                v == Path::new("/sys/bus/usb/drivers/usb-storage")
                    || v == Path::new("/sys/bus/usb/drivers/uas")
            })
    })
}

impl Disk {
    fn end(&self) -> u64 {
        self.bytes / self.sector - 1
    }
    fn backup(&self) -> u64 {
        self.end() - TABLE / self.sector
    }
    fn identify(node: &str) -> Result<Self> {
        let name = disk_name(node)?;
        let sys = Path::new("/sys/block").join(name).canonicalize()?;
        let ufs = sys.starts_with(UFS);
        check(
            sys.file_name().is_some_and(|n| n == name)
                && !sys.join("partition").try_exists()?
                && (ufs || usb_storage(&sys)),
            "Unsupported disk transport",
        )?;
        let bytes = number(&attr(&sys, "size")?)?
            .checked_mul(512)
            .ok_or(io::ErrorKind::InvalidData)?;
        let sector = number(&attr(&sys, "queue/logical_block_size")?)?;
        let seq = number(&attr(&sys, "diskseq")?)?;
        check(
            matches!(sector, 512 | 4096)
                && bytes % sector == 0
                && bytes / sector >= 128
                && bytes <= i64::MAX as u64
                && seq > 0,
            "Unsupported disk geometry",
        )?;
        Ok(Self {
            node: node.into(),
            sys,
            seq,
            bytes,
            sector,
            usb: !ufs,
        })
    }
    fn removable(&self) -> Result<bool> {
        Ok(self.usb && attr(&self.sys, "removable")? == "1" && attr(&self.sys, "ro")? == "0")
    }
    fn kind(&self) -> Result<&'static str> {
        Ok(if self.removable()? {
            "removable USB"
        } else if self.usb {
            "USB read-only"
        } else {
            "UFS read-only"
        })
    }
    // Only open a writer after a matching local approval. O_EXCL on the whole
    // disk also excludes mounted partitions, active swap and device mappers.
    fn open(&self, exclusive: bool, write: bool) -> Result<File> {
        check(!write || exclusive, "Exclusive access required")?;
        if exclusive {
            check(
                self.removable()?,
                "Only a writable removable USB disk is eligible",
            )?;
        }
        const O_NOFOLLOW: i32 = if cfg!(target_arch = "aarch64") {
            1 << 15
        } else {
            1 << 17
        };
        const O_EXCL: i32 = 0o200;
        let meta = fs::symlink_metadata(&self.node)?;
        let dev = meta.rdev();
        let major = (dev >> 8) & 4095;
        let minor = (dev & 255) | ((dev >> 12) & 0xfff00);
        let id = format!("{major}:{minor}");
        check(
            meta.file_type().is_block_device()
                && attr(&self.sys, "dev")? == id
                && Path::new("/sys/dev/block").join(id).canonicalize()? == self.sys,
            "Block device changed",
        )?;
        let file = OpenOptions::new()
            .read(true)
            .write(write)
            .custom_flags(O_NOFOLLOW | if exclusive { O_EXCL } else { 0 })
            .open(&self.node).map_err(|err|{
                if exclusive && err.raw_os_error()==Some(16) {
                    io::Error::other("USB in use. Close file sharing, safely eject the disk, then attach it after Wi-Fi starts.")
                } else {err}
            })?;
        let opened = file.metadata()?;
        check(
            opened.file_type().is_block_device() && opened.rdev() == dev,
            "Block device changed",
        )?;
        let (mut bytes, mut seq, mut sector, mut ro) = (0u64, 0u64, 0u32, 1u32);
        // Linux x86-64 and arm64 BLKGETSIZE64, BLKGETDISKSEQ, BLKSSZGET, BLKROGET.
        let fd = file.as_raw_fd();
        if unsafe {
            ioctl(fd, 0x80081272, &mut bytes) != 0
                || ioctl(fd, 0x80081280, &mut seq) != 0
                || ioctl(fd, 0x1268, &mut sector) != 0
                || ioctl(fd, 0x125e, &mut ro) != 0
        } {
            return Err(io::Error::last_os_error());
        }
        check(
            (bytes, seq, sector as u64) == (self.bytes, self.seq, self.sector)
                && (!exclusive || ro == 0)
                && Self::identify(&self.node)? == *self,
            "Disk changed during selection",
        )?;
        Ok(file)
    }
    fn activity(&self) -> Result<[u64; 4]> {
        check(
            attr(&self.sys, "queue/iostats")? == "1",
            "USB activity counters disabled",
        )?;
        let stats = attr(&self.sys, "stat")?;
        let values = stats
            .split_ascii_whitespace()
            .map(number)
            .collect::<Result<Vec<_>>>()?;
        check(
            values.len() >= 15 && values[8] == 0,
            "USB disk busy or missing activity counters",
        )?;
        // Completed writes, sectors written, completed discards, sectors discarded.
        Ok([values[4], values[6], values[11], values[13]])
    }
    // A kernel partition map may be stale after an interrupted operation.
    // Require exactly the GPT extents in sysfs, in units of 512 bytes.
    fn kernel_map(&self, gpt: &Gpt) -> Result<()> {
        let idle = |path: &Path| {
            check(
                fs::read_dir(path.join("holders"))?.next().is_none(),
                "USB disk in use",
            )
        };
        idle(&self.sys)?;
        let factor = self.sector / 512;
        let mut expected = gpt
            .parts(self)?
            .into_iter()
            .map(|p| {
                (
                    p.index as u64,
                    p.first * factor,
                    (p.last - p.first + 1) * factor,
                )
            })
            .collect::<BTreeSet<_>>();
        for entry in fs::read_dir(&self.sys)? {
            let entry = entry?;
            let part = entry.path();
            if !entry.file_type()?.is_dir() || !part.join("partition").try_exists()? {
                continue;
            }
            idle(&part)?;
            let actual = (
                number(&attr(&part, "partition")?)?,
                number(&attr(&part, "start")?)?,
                number(&attr(&part, "size")?)?,
            );
            check(
                expected.remove(&actual),
                "Kernel partition map differs from GPT",
            )?;
        }
        check(expected.is_empty(), "Missing USB partitions in kernel map")
    }
}

fn power() -> Result<()> {
    let path = Path::new("/sys/class/power_supply/qcom-battmgr-bat");
    // Same source epoch and fault flags as grafit_health.hpp.
    let epoch = || -> Result<[u64; 4]> {
        let v = attr(path, "device/uke_battmgr_state")?
            .split_ascii_whitespace()
            .map(number)
            .collect::<Result<Vec<_>>>()?;
        check(
            v.len() == 12 && v[0] == 1 && v[4..9] == [1, 0, 0, 0, 0] && v[11] != 0,
            "Battery source unavailable",
        )?;
        Ok([v[1], v[2], v[3], v[11]])
    };
    let start = epoch()?;
    check(
        (40..=100).contains(&number(&attr(path, "capacity")?)?)
            && number(&attr(path, "temp")?)? <= 450
            && attr(path, "health")? == "Good"
            && matches!(
                attr(path, "status")?.as_str(),
                "Charging" | "Full" | "Discharging"
            )
            && start == epoch()?,
        "Healthy battery at 40% or more required",
    )
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Gpt {
    mbr: Vec<u8>,
    primary: Vec<u8>,
    entries: Vec<u8>,
    backup: Vec<u8>,
}

#[derive(Debug, PartialEq, Eq)]
struct Part {
    index: usize,
    first: u64,
    last: u64,
    name: String,
}

fn read_at(file: &File, offset: u64, length: u64) -> Result<Vec<u8>> {
    let mut bytes = vec![0; length as usize];
    file.read_exact_at(&mut bytes, offset)?;
    Ok(bytes)
}

fn header_crc(header: &[u8]) -> u32 {
    let mut tmp = header[..92].to_vec();
    tmp[16..20].fill(0);
    checksum(&tmp)
}

impl Gpt {
    fn editable(&self, p: &Part) -> bool {
        let e = &self.entries[(p.index - 1) * 128..p.index * 128];
        e[..16] == LINUX_DATA && wide(e, 48) == 0
    }
    fn grown_end(&self, d: &Disk, p: &Part, mib: u64) -> Result<u64> {
        let unit = MIB / d.sector;
        check(
            mib > 0 && mib <= d.bytes / MIB && p.first % unit == 0,
            "Expected an aligned partition and a valid size in MiB",
        )?;
        let end = p.first + mib * unit - 1;
        check(
            end > p.last,
            "Select a larger size. Shrinking is unsupported",
        )?;
        check(
            end <= self.last()
                && self
                    .parts(d)?
                    .iter()
                    .all(|q| q.first <= p.first || q.first > end),
            "Expansion would overlap a partition or GPT metadata",
        )?;
        Ok(end)
    }
    fn count(&self) -> usize {
        word(&self.primary, 80) as usize
    }
    fn first(&self) -> u64 {
        wide(&self.primary, 40)
    }
    fn last(&self) -> u64 {
        wide(&self.primary, 48)
    }
    fn read(file: &File, d: &Disk) -> Result<Self> {
        let sector = d.sector;
        let g = Self {
            mbr: read_at(file, 0, sector)?,
            primary: read_at(file, sector, sector)?,
            entries: read_at(file, 2 * sector, TABLE)?,
            backup: read_at(file, d.end() * sector, sector)?,
        };
        check(g.mbr[510..512] == [0x55, 0xaa], "Missing MBR signature")?;
        if d.usb {
            let p = &g.mbr[446..462];
            check(
                p[0] == 0
                    && p[4] == 0xee
                    && word(p, 8) == 1
                    && word(p, 12) == d.end().min(u32::MAX as u64) as u32
                    && g.mbr[462..510] == [0; 48],
                "Missing, hybrid or stale protective MBR",
            )?;
        }
        let count = g.count();
        check(
            (32..=128).contains(&count)
                && count % 32 == 0
                && (!d.usb || count == 128)
                && g.first() >= 2 + TABLE / sector
                && g.first() <= g.last()
                && g.last() < d.backup()
                && g.primary[56..72] != [0; 16],
            "Unsupported GPT extent, GUID or entry count",
        )?;
        let size = count * 128;
        for (h, here, other, table) in [
            (&g.primary, 1, d.end(), 2),
            (&g.backup, d.end(), 1, d.backup()),
        ] {
            check(
                &h[..8] == b"EFI PART"
                    && word(h, 8) == 0x10000
                    && word(h, 12) == 92
                    && word(h, 16) == header_crc(h)
                    && word(h, 20) == 0
                    && wide(h, 24) == here
                    && wide(h, 32) == other
                    && wide(h, 72) == table
                    && h[40..72] == g.primary[40..72]
                    && word(h, 80) as usize == count
                    && word(h, 84) == 128
                    && word(h, 88) == checksum(&g.entries[..size]),
                "GPT header, geometry or checksum mismatch",
            )?;
        }
        check(
            read_at(file, d.backup() * sector, size as u64)? == g.entries[..size],
            "Backup GPT entries differ",
        )?;
        g.parts(d)?;
        Ok(g)
    }
    fn parts(&self, d: &Disk) -> Result<Vec<Part>> {
        let mut ids = BTreeSet::new();
        let mut parts = Vec::new();
        for (i, e) in self
            .entries
            .chunks_exact(128)
            .take(self.count())
            .enumerate()
        {
            if e == [0; 128] {
                continue;
            }
            let first = wide(e, 32);
            let last = wide(e, 40);
            let units = e[56..]
                .chunks_exact(2)
                .map(|s| u16::from_le_bytes([s[0], s[1]]));
            let name = char::decode_utf16(units.take_while(|&x| x != 0))
                .map(|c| c.ok().filter(|v| v.is_ascii_graphic()).unwrap_or('_'))
                .collect::<String>();
            // Uke reserves the last extent with a zero type and read-only bit.
            let oem = !d.usb
                && d.sector == 4096
                && name == "last_parti"
                && e[76..] == [0; 52]
                && wide(e, 48) == 1 << 60
                && last == self.last();
            check(
                (e[..16] != [0; 16] || oem)
                    && e[16..32] != [0; 16]
                    && ids.insert(&e[16..32])
                    && first >= self.first()
                    && first <= last
                    && last <= self.last(),
                "Invalid GPT entry or duplicate partition GUID",
            )?;
            parts.push(Part {
                index: i + 1,
                first,
                last,
                name,
            });
        }
        parts.sort_by_key(|p| p.first);
        check(
            parts.windows(2).all(|p| p[0].last < p[1].first),
            "Overlapping GPT partitions",
        )?;
        Ok(parts)
    }
    fn report(&self, d: &Disk, action: &str, kind: &str) -> Result<String> {
        let parts = self.parts(d)?;
        let mut s = format!(
            "{} {} GPT OK, {} partitions, {} bytes, {} bytes/LBA\n",
            d.node,
            kind,
            parts.len(),
            d.bytes,
            d.sector
        );
        if action == "verify" {
            return Ok(s);
        }
        let mut cursor = self.first();
        let mut free = 0;
        for next in parts.iter().map(Some).chain([None]) {
            let end = next.map_or(self.last() + 1, |p| p.first);
            if cursor < end {
                free += end - cursor;
                let start = (cursor * d.sector).div_ceil(MIB);
                let size = (end * d.sector / MIB).saturating_sub(start);
                s.push_str(&format!(
                    "free LBA {}..{} aligned start={} size={} MiB\n",
                    cursor,
                    end - 1,
                    start,
                    size
                ));
            }
            if let Some(p) = next {
                if action == "map" {
                    s.push_str(&format!(
                        "#{} LBA {}..{} {}\n",
                        p.index, p.first, p.last, p.name
                    ));
                }
                cursor = p.last + 1;
            }
        }
        s.push_str(&format!("Unallocated: {} bytes", free * d.sector));
        Ok(s)
    }
    fn update_crc(&mut self) {
        let crc = checksum(&self.entries[..self.count() * 128]);
        for h in [&mut self.primary, &mut self.backup] {
            h[88..92].copy_from_slice(&crc.to_le_bytes());
            let header = header_crc(h);
            h[16..20].copy_from_slice(&header.to_le_bytes());
        }
    }
    fn create(&mut self, d: &Disk, start: u64, size: u64) -> Result<usize> {
        let unit = MIB / d.sector;
        check(
            start > 0 && size > 0 && start <= d.bytes / MIB && size <= d.bytes / MIB - start,
            "Choose a positive start and size within this disk",
        )?;
        let first = start * unit;
        let last = (start + size) * unit - 1;
        check(
            first >= self.first()
                && last <= self.last()
                && self
                    .parts(d)?
                    .iter()
                    .all(|p| last < p.first || first > p.last),
            "Select a free range within the usable GPT extent",
        )?;
        let count = self.count();
        let (index, e) = self
            .entries
            .chunks_exact_mut(128)
            .take(count)
            .enumerate()
            .find(|(_, e)| e.iter().all(|&b| b == 0))
            .ok_or_else(|| io::Error::other("GPT entry array full"))?;
        e[..16].copy_from_slice(&LINUX_DATA);
        check(
            unsafe { getrandom(e[16..32].as_mut_ptr(), 16, 0) } == 16,
            "Failed to generate a new partition GUID",
        )?;
        e[23] = (e[23] & 15) | 0x40;
        e[24] = (e[24] & 63) | 0x80;
        e[32..40].copy_from_slice(&first.to_le_bytes());
        e[40..48].copy_from_slice(&last.to_le_bytes());
        for (v, x) in e[56..].chunks_exact_mut(2).zip("UkeData".encode_utf16()) {
            v.copy_from_slice(&x.to_le_bytes());
        }
        self.update_crc();
        self.parts(d)?;
        Ok(index + 1)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Edit {
    Create(u64, u64),
    Delete(u64),
    // Available only through the offline Grafit panel, never Edit::parse.
    Remove(u64),
    Grow(u64, u64),
    Rename(u64, String),
    Undo,
    Ext4(u64),
}

impl Edit {
    fn reversible(&self) -> bool {
        matches!(
            self,
            Self::Create(..) | Self::Remove(_) | Self::Grow(..) | Self::Rename(..)
        )
    }
    fn parse<'a>(args: &[&'a str]) -> Result<(&'a str, Self)> {
        match args {
            ["partition", "create", node, start, size] => {
                Ok((node, Self::Create(number(start)?, number(size)?)))
            }
            ["partition", "delete", node, n] => Ok((node, Self::Delete(number(n)?))),
            _ => Err(io::ErrorKind::InvalidInput.into()),
        }
    }
}

struct Plan {
    disk: Disk,
    before: Gpt,
    after: Gpt,
    edit: Edit,
    index: usize,
    activity: [u64; 4],
    created: Instant,
    reviewed: bool,
}

impl Plan {
    fn unchanged(&self, disk: &Disk, before: &Gpt, activity: [u64; 4]) -> bool {
        self.disk == *disk && self.after == *before && self.activity == activity
    }

    fn make(
        disk: Disk,
        before: Gpt,
        edit: Edit,
        activity: [u64; 4],
        undo: Option<&Self>,
    ) -> Result<Self> {
        check(disk.usb && before.count() == 128, "USB GPT required")?;
        let mut after = before.clone();
        let previous = || {
            undo.filter(|p| p.unchanged(&disk, &before, activity))
                .ok_or_else(|| io::Error::other("No untouched USB edit to undo"))
        };
        let index = match edit {
            Edit::Create(start, size) => after.create(&disk, start, size)?,
            Edit::Delete(_) | Edit::Undo => {
                let original = previous()?;
                if let Edit::Delete(n) = edit {
                    check(
                        matches!(original.edit, Edit::Create(..)) && original.index as u64 == n,
                        "Only the most recent untouched creation can be undone",
                    )?;
                }
                check(original.edit.reversible(), "No reversible edit")?;
                after = original.before.clone();
                original.index
            }
            Edit::Remove(n) | Edit::Grow(n, _) | Edit::Rename(n, _) | Edit::Ext4(n) => {
                let p = before
                    .parts(&disk)?
                    .into_iter()
                    .find(|p| p.index as u64 == n)
                    .ok_or_else(|| io::Error::other("Missing partition"))?;
                check(
                    before.editable(&p),
                    "Select an unprotected Linux data partition",
                )?;
                let e = &mut after.entries[(p.index - 1) * 128..p.index * 128];
                match &edit {
                    Edit::Remove(_) => e.fill(0),
                    Edit::Grow(_, mib) => {
                        let end = before.grown_end(&disk, &p, *mib)?;
                        e[40..48].copy_from_slice(&end.to_le_bytes());
                    }
                    Edit::Rename(_, name) => {
                        check(
                            (1..=36).contains(&name.len())
                                && name
                                    .bytes()
                                    .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b)),
                            "Use 1 to 36 letters, digits, dots, underscores or hyphens",
                        )?;
                        e[56..].fill(0);
                        for (field, c) in e[56..].chunks_exact_mut(2).zip(name.bytes()) {
                            field[0] = c;
                        }
                        check(after != before, "Name is unchanged")?;
                    }
                    Edit::Ext4(_) => {
                        let original = previous()?;
                        check(
                            original.index == p.index
                                && matches!(original.edit, Edit::Create(..))
                                && format_usb::fits((p.last - p.first + 1) * disk.sector),
                            "Select a fresh untouched 32–256 MiB creation",
                        )?;
                    }
                    _ => return Err(io::ErrorKind::InvalidInput.into()),
                }
                after.update_crc();
                after.parts(&disk)?;
                p.index
            }
        };
        Ok(Self {
            disk,
            before,
            after,
            edit,
            index,
            activity,
            created: Instant::now(),
            reviewed: false,
        })
    }
    fn entry(&self) -> &[u8] {
        let range = (self.index - 1) * 128..self.index * 128;
        let e = &self.after.entries[range.clone()];
        if e == [0; 128] {
            &self.before.entries[range]
        } else {
            e
        }
    }
    fn operation(&self) -> String {
        match &self.edit {
            Edit::Create(..) => "create".into(),
            Edit::Delete(..) | Edit::Remove(..) => "delete".into(),
            Edit::Grow(..) => "grow GPT only (filesystem unchanged)".into(),
            Edit::Rename(_, name) => format!("set GPT name to {name} on"),
            Edit::Undo => {
                let range = (self.index - 1) * 128..self.index * 128;
                let from = &self.before.entries[range.clone()];
                let to = &self.after.entries[range];
                if from == [0; 128] {
                    "undo deletion and restore entry".into()
                } else if to == [0; 128] {
                    "undo creation and delete entry".into()
                } else if wide(from, 40) != wide(to, 40) {
                    "undo GPT growth on".into()
                } else {
                    "restore previous GPT name on".into()
                }
            }
            Edit::Ext4(_) => "format ext4".into(),
        }
    }
    fn summary(&self) -> String {
        let e = self.entry();
        format!(
            "{} {} MiB USB diskseq={} {} #{} LBA {}..{} ({} MiB)",
            self.disk.node,
            self.disk.bytes / MIB,
            self.disk.seq,
            self.operation(),
            self.index,
            wide(e, 32),
            wide(e, 40),
            (wide(e, 40) - wide(e, 32) + 1) * self.disk.sector / MIB
        )
    }
    fn prompt(&self) -> String {
        let (action, start, size) = match self.edit {
            Edit::Create(start, size) => ("Create", start, size),
            Edit::Delete(_) => {
                let e = &self.before.entries[(self.index - 1) * 128..self.index * 128];
                let unit = MIB / self.disk.sector;
                (
                    "Delete",
                    wide(e, 32) / unit,
                    (wide(e, 40) - wide(e, 32) + 1) / unit,
                )
            }
            _ => return self.summary(),
        };
        format!(
            "{} {} #{} at {} MiB, {} MiB. GPT write. Risk of data loss.",
            action, self.disk.node, self.index, start, size
        )
    }
    fn matches(&self, d: &Disk, edit: &Edit, activity: [u64; 4]) -> Result<()> {
        check(
            self.created.elapsed() <= Duration::from_secs(120)
                && d == &self.disk
                && edit == &self.edit
                && activity == self.activity,
            "Expired or changed preview. Run --dry-run again",
        )
    }
    fn write(&self, file: &File) -> Result<()> {
        let d = &self.disk;
        check(!matches!(self.edit, Edit::Ext4(_)), "Expected a GPT change")?;
        check(
            Gpt::read(file, d)? == self.before,
            "GPT changed since preview",
        )?;
        // Each update touches one entry sector and its header. Flush and check
        // the secondary pair before touching the primary, preserving one valid
        // copy across an interruption. Never rewrite MBR or partition payload.
        let sector = d.sector;
        let block = (self.index as u64 - 1) * 128 / sector;
        let start = (block * sector) as usize;
        let changes = &self.after.entries[start..start + sector as usize];
        for (table, header, h) in [
            (d.backup(), d.end(), &self.after.backup),
            (2, 1, &self.after.primary),
        ] {
            let off = (table + block) * sector;
            file.write_all_at(changes, off)?;
            file.write_all_at(h, header * sector)?;
            file.sync_all()?;
            check(
                read_at(file, off, sector)? == changes
                    && read_at(file, header * sector, sector)? == *h,
                "GPT write readback failed. Stop and inspect the disk",
            )?;
        }
        check(
            Gpt::read(file, d)? == self.after,
            "GPT verification failed. Stop and inspect the disk",
        )
    }
}

#[derive(Default)]
struct Session {
    pending: Option<Plan>,
    undo: Option<Plan>,
}
static SESSION: Mutex<Session> = Mutex::new(Session {
    pending: None,
    undo: None,
});

fn list() -> Result<String> {
    let mut rows = Vec::new();
    for entry in fs::read_dir("/sys/block")? {
        let node = format!("/dev/{}", entry?.file_name().to_string_lossy());
        let Ok(d) = Disk::identify(&node) else {
            continue;
        };
        rows.push(format!(
            "{} {} {} MiB {} bytes/LBA",
            node,
            d.kind()?,
            d.bytes / MIB,
            d.sector
        ));
    }
    rows.sort();
    Ok(if rows.is_empty() {
        "No supported disks".into()
    } else {
        rows.join("\n")
    })
}

// Bind the local dialog to this exact preview. A replacement preview, even
// with identical arguments, never inherits the previous dialog's approval.
pub fn review(args: &[&str]) -> Result<String> {
    let mut session = SESSION.try_lock().map_err(|_| io::ErrorKind::WouldBlock)?;
    let plan = session
        .pending
        .as_mut()
        .ok_or_else(|| io::Error::other("Run --dry-run first"))?;
    plan.reviewed = false;
    let command = args
        .strip_suffix(&["CONFIRM"])
        .ok_or(io::ErrorKind::InvalidInput)?;
    let (node, edit) = Edit::parse(command)?;
    let disk = Disk::identify(node)?;
    plan.matches(&disk, &edit, disk.activity()?)?;
    power()?;
    let file = disk.open(true, false)?;
    disk.kernel_map(&plan.before)?;
    check(
        Gpt::read(&file, &disk)? == plan.before,
        "GPT changed since preview",
    )?;
    plan.reviewed = true;
    Ok(plan.prompt())
}

pub fn run(args: &[&str], confirmed: bool) -> Result<String> {
    let mut session = SESSION.try_lock().map_err(|_| io::ErrorKind::WouldBlock)?;
    match args {
        ["partition"] | ["partition", "help"] => return Ok(HELP.into()),
        ["partition", "list"] => return list(),
        ["partition", action @ ("map" | "free" | "verify"), node]
        | ["disk", "gpt", action @ "verify", node] => {
            let disk = Disk::identify(node)?;
            let file = disk.open(false, false)?;
            return Gpt::read(&file, &disk)?.report(&disk, action, disk.kind()?);
        }
        _ => (),
    }
    let (mode, command) = args.split_last().ok_or(io::ErrorKind::InvalidInput)?;
    check(
        matches!((*mode, confirmed), ("--dry-run", false) | ("CONFIRM", true)),
        "Run --dry-run first, then confirm locally",
    )?;
    let preview = session.pending.take();
    let (node, edit) = Edit::parse(command)?;
    let disk = Disk::identify(node)?;
    if !confirmed {
        let file = disk.open(true, false)?;
        let gpt = Gpt::read(&file, &disk)?;
        disk.kernel_map(&gpt)?;
        let activity = disk.activity()?;
        let plan = Plan::make(disk, gpt, edit, activity, session.undo.as_ref())?;
        let text = format!(
            "Dry run: {}. No write. Repeat with CONFIRM and approve locally within 120 seconds.",
            plan.summary()
        );
        session.pending = Some(plan);
        return Ok(text);
    }
    let plan = preview.ok_or_else(|| io::Error::other("Missing --dry-run"))?;
    check(plan.reviewed, "Review the preview on the tablet first")?;
    plan.matches(&disk, &edit, disk.activity()?)?;
    power()?;
    let file = disk.open(true, true)?;
    disk.kernel_map(&plan.before)?;
    plan.matches(&disk, &edit, disk.activity()?)?;
    commit(&mut session, plan, &file)
}

fn commit(session: &mut Session, mut plan: Plan, file: &File) -> Result<String> {
    let disk = &plan.disk;
    session.undo = None;
    plan.write(file).map_err(|e| {
        io::Error::other(format!(
            "GPT transaction stopped. Verify both copies before reuse. {e}"
        ))
    })?;
    // BLKRRPART. Never retry a write in response to a failed kernel rescan.
    if unsafe { ioctl(file.as_raw_fd(), 0x125f, 0usize) } != 0
        || disk.kernel_map(&plan.after).is_err()
    {
        return Err(io::Error::other(
            "GPT written and verified. Kernel rescan failed. Reconnect USB before use",
        ));
    }
    let text = format!("Verified both GPT copies and rescanned: {}", plan.summary());
    if plan.edit.reversible() {
        // Four sectors written by Plan::write. More sectors or any discard
        // may indicate another writer. Never offer an undo in that case.
        if let Some(activity) = disk.activity().ok().filter(|v| {
            v[1].checked_sub(plan.activity[1]) == Some(4 * disk.sector / 512)
                && v[2..] == plan.activity[2..]
        }) {
            plan.activity = activity;
            session.undo = Some(plan);
        } else {
            return Ok(format!("{text}. Undo unavailable"));
        }
    }
    Ok(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    // These fixtures use unlinked sparse files, never the block-device opener.
    pub(super) fn image(sector: u64) -> (File, Disk, Gpt) {
        image_size(sector, 32 * MIB)
    }
    pub(super) fn image_size(sector: u64, bytes: u64) -> (File, Disk, Gpt) {
        let disk = Disk {
            node: "fixture".into(),
            sys: "fixture".into(),
            seq: 42,
            bytes,
            sector,
            usb: true,
        };
        let path = std::env::temp_dir().join(format!(
            "uke-gpt-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let f = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .unwrap();
        fs::remove_file(path).unwrap();
        f.set_len(disk.bytes).unwrap();
        let blank = vec![0; sector as usize];
        let mut g = Gpt {
            mbr: blank.clone(),
            primary: blank.clone(),
            backup: blank,
            entries: vec![0; TABLE as usize],
        };
        g.mbr[450] = 0xee;
        g.mbr[454] = 1;
        g.mbr[458..462].copy_from_slice(&(disk.end() as u32).to_le_bytes());
        g.mbr[510..512].copy_from_slice(&[0x55, 0xaa]);
        for (h, here, other, table) in [
            (&mut g.primary, 1, disk.end(), 2),
            (&mut g.backup, disk.end(), 1, disk.backup()),
        ] {
            h[..8].copy_from_slice(b"EFI PART");
            h[10] = 1;
            h[12] = 92;
            h[24..32].copy_from_slice(&here.to_le_bytes());
            h[32..40].copy_from_slice(&other.to_le_bytes());
            h[40..48].copy_from_slice(&(2 + TABLE / sector).to_le_bytes());
            h[48..56].copy_from_slice(&(disk.backup() - 1).to_le_bytes());
            h[56] = 1;
            h[72..80].copy_from_slice(&table.to_le_bytes());
            h[80] = 128;
            h[84] = 128;
        }
        g.update_crc();
        save(&f, &disk, &g);
        (f, disk, g)
    }
    pub(super) fn save(f: &File, d: &Disk, g: &Gpt) {
        for (at, bytes) in [
            (0, &g.mbr),
            (1, &g.primary),
            (2, &g.entries),
            (d.backup(), &g.entries),
            (d.end(), &g.backup),
        ] {
            f.write_all_at(bytes, at * d.sector).unwrap();
        }
    }
    #[test]
    fn sparse_create_undo_and_payload() {
        for s in [512, 4096] {
            let (f, d, mut g) = image(s);
            g.create(&d, 1, 4).unwrap();
            save(&f, &d, &g);
            f.write_all_at(b"preserve", MIB).unwrap();
            f.write_all_at(b"still here", 8 * MIB).unwrap();
            let plan = Plan::make(d.clone(), g.clone(), Edit::Create(8, 6), [0; 4], None).unwrap();
            assert_eq!(Gpt::read(&f, &d).unwrap(), g);
            assert_eq!(plan.index, 2);
            assert!(plan.summary().contains("create #2"));
            assert!(!plan.reviewed);
            assert!(plan
                .prompt()
                .starts_with("Create fixture #2 at 8 MiB, 6 MiB"));
            assert!(plan.prompt().is_ascii() && plan.prompt().len() <= 105);
            plan.write(&f).unwrap();
            let changed = Gpt::read(&f, &d).unwrap();
            assert_eq!(changed, plan.after);
            let map = changed.report(&d, "map", "USB").unwrap();
            assert!(map.contains("start=5 size=3 MiB"));
            assert!(map.contains("start=14 size=17 MiB"));
            assert!(map.contains("#2 LBA"));
            let undo =
                Plan::make(d.clone(), changed, Edit::Delete(2), [0; 4], Some(&plan)).unwrap();
            assert!(undo
                .prompt()
                .starts_with("Delete fixture #2 at 8 MiB, 6 MiB"));
            assert!(undo.prompt().contains("data loss"));
            undo.write(&f).unwrap();
            assert_eq!(Gpt::read(&f, &d).unwrap(), g);
            assert_eq!(read_at(&f, MIB, 8).unwrap(), b"preserve");
            assert_eq!(read_at(&f, 8 * MIB, 10).unwrap(), b"still here");
        }
    }
    #[test]
    fn invalid_extents_and_forged_undo() {
        let (_, d, mut g) = image(512);
        g.create(&d, 12, 3).unwrap();
        for (start, size) in [
            (0, 1),
            (1, 0),
            (1, 31),
            (12, 1),
            (10, 3),
            (14, 2),
            (u64::MAX, 1),
            (1, u64::MAX),
        ] {
            assert!(g.create(&d, start, size).is_err());
        }
        let plan = Plan::make(d.clone(), g.clone(), Edit::Create(1, 11), [0; 4], None).unwrap();
        assert!(Plan::make(d.clone(), plan.after.clone(), Edit::Delete(2), [0; 4], None).is_err());
        assert!(Plan::make(
            d.clone(),
            plan.after.clone(),
            Edit::Delete(1),
            [0; 4],
            Some(&plan)
        )
        .is_err());
        assert!(Plan::make(
            d.clone(),
            plan.after.clone(),
            Edit::Delete(2),
            [1; 4],
            Some(&plan)
        )
        .is_err());
        assert!(Plan::make(d, g, Edit::Delete(2), [0; 4], Some(&plan)).is_err());
    }
    #[test]
    fn rejects_corruption_hybrid_and_overlaps() {
        let (f, d, mut g) = image(512);
        g.create(&d, 2, 1).unwrap();
        for offset in [466, 512 + 16, 1024, d.backup() * 512, d.end() * 512 + 56] {
            save(&f, &d, &g);
            f.write_all_at(&[read_at(&f, offset, 1).unwrap()[0] ^ 1], offset)
                .unwrap();
            assert!(Gpt::read(&f, &d).is_err());
        }
        g.entries.copy_within(0..128, 128);
        g.entries[144] ^= 1;
        g.update_crc();
        save(&f, &d, &g);
        assert!(Gpt::read(&f, &d).is_err());
        g.entries[160..168].copy_from_slice(&2048u64.to_le_bytes());
        g.entries[168..176].copy_from_slice(&4095u64.to_le_bytes());
        g.entries[144] ^= 1;
        g.update_crc();
        save(&f, &d, &g);
        assert!(Gpt::read(&f, &d).is_err());
    }
    #[test]
    fn stale_preview_and_target_swap() {
        let (f, mut d, mut g) = image(4096);
        let mut p = Plan::make(d.clone(), g.clone(), Edit::Create(1, 1), [0; 4], None).unwrap();
        assert!(p.matches(&d, &Edit::Create(1, 2), [0; 4]).is_err());
        assert!(p.matches(&d, &p.edit, [1; 4]).is_err());
        d.seq += 1;
        assert!(p.matches(&d, &p.edit, [0; 4]).is_err());
        d.seq -= 1;
        p.created -= Duration::from_secs(121);
        assert!(p.matches(&d, &p.edit, [0; 4]).is_err());
        g.create(&d, 3, 1).unwrap();
        save(&f, &d, &g);
        assert!(p.write(&f).is_err());
        assert_eq!(Gpt::read(&f, &d).unwrap(), g);
    }
    #[test]
    fn oem_reservation_is_occupied_and_read_only() {
        let (f, mut d, mut g) = image(4096);
        d.usb = false;
        let last = g.last();
        let e = &mut g.entries[..128];
        e[16] = 1;
        e[32..40].copy_from_slice(&(last - 63).to_le_bytes());
        e[40..48].copy_from_slice(&last.to_le_bytes());
        e[55] = 0x10;
        for (b, c) in e[56..].chunks_exact_mut(2).zip(b"last_parti") {
            b[0] = *c;
        }
        g.update_crc();
        save(&f, &d, &g);
        assert!(Gpt::read(&f, &d)
            .unwrap()
            .report(&d, "map", d.kind().unwrap())
            .unwrap()
            .contains("last_parti"));
        assert!(d.open(true, true).is_err());
        assert!(Plan::make(d.clone(), g, Edit::Create(1, 1), [0; 4], None).is_err());
        d.usb = true;
        assert!(Gpt::read(&f, &d).is_err());
    }
    #[test]
    fn kernel_map_requires_matching_idle_partitions() {
        let (_, mut d, mut g) = image(4096);
        g.create(&d, 1, 4).unwrap();
        d.sys = std::env::temp_dir().join(format!(
            "uke-map-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        fs::create_dir(&d.sys).unwrap();
        fs::create_dir(d.sys.join("holders")).unwrap();
        assert!(d.kernel_map(&g).is_err());
        let part = d.sys.join("disk1");
        fs::create_dir(&part).unwrap();
        fs::create_dir(part.join("holders")).unwrap();
        for (key, value) in [("partition", "1"), ("start", "2048"), ("size", "8192")] {
            fs::write(part.join(key), value).unwrap();
        }
        d.kernel_map(&g).unwrap();
        fs::write(part.join("size"), "8191").unwrap();
        assert!(d.kernel_map(&g).is_err());
        fs::write(part.join("size"), "8192").unwrap();
        fs::write(part.join("holders/dm-0"), "").unwrap();
        assert!(d.kernel_map(&g).is_err());
        fs::create_dir(d.sys.join("queue")).unwrap();
        fs::write(d.sys.join("queue/iostats"), "1\n").unwrap();
        fs::write(d.sys.join("stat"), " 0  0 0 0 1 0 2 0 0 0 0 3 0 4 0 0 0\n").unwrap();
        assert_eq!(d.activity().unwrap(), [1, 2, 3, 4]);
        fs::write(d.sys.join("stat"), "0 0 0 0 1 0 2 0 1 0 0 3 0 4 0 0 0\n").unwrap();
        assert!(d.activity().is_err());
        fs::remove_dir_all(d.sys).unwrap();
    }
    #[test]
    fn whole_disks_and_local_confirmation_only() {
        assert_eq!(disk_name("/dev/sdaa").unwrap(), "sdaa");
        for bad in [
            "/tmp/test",
            "/dev/sda1",
            "/dev/sd../sda",
            "/dev/mapper/usr",
            "/dev/sd",
        ] {
            assert!(disk_name(bad).is_err());
        }
        assert!(run(
            &["partition", "create", "fixture", "1", "2", "CONFIRM"],
            false
        )
        .is_err());
        assert!(run(&["partition", "delete", "fixture", "1", "--dry-run"], true).is_err());
        assert!(run(&["partition", "delete", "fixture", "1"], true).is_err());
        assert!(review(&["partition", "delete", "fixture", "1", "CONFIRM"]).is_err());
        assert!(Edit::parse(&["partition", "create", "fixture", "1", "-1"]).is_err());
    }
}

#[path = "file_media.rs"]
pub(crate) mod media;

#[path = "partition_inspect.rs"]
pub(crate) mod inspection;

#[path = "partition_format.rs"]
mod format_usb;
#[path = "partition_panel.rs"]
mod panel;

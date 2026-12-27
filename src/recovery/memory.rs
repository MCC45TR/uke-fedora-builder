// SPDX-License-Identifier: MIT
//! Recovery-only memory policy. No backing device or swap file. A newly
//! allocated virtual disk is the only possible target for mkswap/swapon.
use crate::{read, Backend};
use std::{
    fs, io,
    os::unix::fs::{FileTypeExt, MetadataExt},
    path::Path,
    sync::atomic::{AtomicU32, Ordering},
};

const MIB: u64 = 1 << 20;
const CONTROL: &str = "/sys/class/zram-control";
const SWAPPINESS: &str = "/proc/sys/vm/swappiness";
const NONE: u32 = u32::MAX;
static OWN: AtomicU32 = AtomicU32::new(NONE);
static ORIGINAL: AtomicU32 = AtomicU32::new(NONE);
static WORK: AtomicU32 = AtomicU32::new(0);
pub(crate) fn limit() -> u32 {
    WORK.load(Ordering::Relaxed)
}
pub(crate) fn ceiling(free: u64, profile: u32) -> Option<u64> {
    let guard = (free / 8).max(1024 * MIB);
    let max = free.saturating_sub(guard);
    let bytes = match profile {
        0 => max,
        1 => max.min(512 * MIB),
        2 => max.min(2048 * MIB),
        _ => return None,
    } & !4095;
    (bytes >= 16 * MIB).then_some(bytes)
}
fn memory_kib(s: &str, k: &str) -> u64 {
    s.lines()
        .find_map(|l| l.strip_prefix(k)?.split_whitespace().next()?.parse().ok())
        .unwrap_or(0)
}
fn pressure(s: &str, kind: &str) -> u64 {
    s.lines()
        .find_map(|line| {
            let mut fields = line.split_whitespace();
            if fields.next()? != kind {
                return None;
            }
            let avg = fields
                .find_map(|f| f.strip_prefix("avg10="))?
                .parse::<f64>()
                .ok()?;
            (0.0..=100.0)
                .contains(&avg)
                .then(|| (avg * 100.0).round() as u64)
        })
        .unwrap_or(u64::MAX)
}
fn plan(total: u64, free: u64, size: u32) -> Option<u64> {
    if free < 1536 * MIB || free > total || size > 2 {
        return None;
    }
    let bytes = (total / [8, 4, 2][size as usize]).min(4 << 30) / MIB * MIB;
    (bytes >= 128 * MIB).then_some(bytes)
}
fn kb(mem: &str, k: &str) -> u64 {
    memory_kib(mem, k).saturating_mul(1024)
}
fn swap_empty(table: &str) -> bool {
    let mut lines = table.lines();
    lines.next().is_some_and(|h| h.starts_with("Filename")) && lines.next().is_none()
}
fn own_use(table: &str, id: u32) -> Option<u64> {
    let mut rows = table.lines().skip(1);
    let mut fields = rows.next()?.split_ascii_whitespace();
    if rows.next().is_some()
        || fields.next()? != format!("/dev/zram{id}")
        || fields.next()? != "partition"
    {
        return None;
    }
    fields.nth(1)?.parse().ok()
}
pub(crate) fn stat() -> String {
    let id = OWN.load(Ordering::Relaxed);
    read(format!(
        "/sys/block/zram{}/mm_stat",
        if id == NONE { 0 } else { id }
    ))
}
#[no_mangle]
extern "C" fn recovery_ram_info(out: &mut [u64; 14]) {
    let mem = read("/proc/meminfo");
    let free = kb(&mem, "MemAvailable:");
    let total = kb(&mem, "MemTotal:");
    let psi = read("/proc/pressure/memory");
    let id = OWN.load(Ordering::Relaxed);
    let table = read("/proc/swaps");
    *out = [
        pressure(&psi, "some"),
        pressure(&psi, "full"),
        kb(&mem, "AnonPages:"),
        kb(&mem, "SReclaimable:"),
        limit() as u64,
        ceiling(free, limit()).unwrap_or(0),
        plan(total, free, 0).unwrap_or(0),
        plan(total, free, 1).unwrap_or(0),
        plan(total, free, 2).unwrap_or(0),
        if id == NONE {
            if swap_empty(&table) {
                0
            } else {
                2
            }
        } else {
            1
        },
        read(SWAPPINESS).parse().unwrap_or(0),
        kb(&mem, "Dirty:"),
        kb(&mem, "Writeback:"),
        own_use(&table, id).unwrap_or(u64::MAX),
    ];
}
fn require(b: bool) -> io::Result<()> {
    b.then_some(())
        .ok_or_else(|| io::Error::from(io::ErrorKind::PermissionDenied))
}
fn identify(id: u32) -> io::Result<(String, String)> {
    let name = format!("zram{id}");
    let node = format!("/dev/{name}");
    let sys = format!("/sys/devices/virtual/block/{name}");
    require(fs::canonicalize(format!("/sys/block/{name}"))? == Path::new(&sys))?;
    let m = fs::symlink_metadata(&node)?;
    let r = m.rdev();
    let maj = ((r >> 8) & 0xfff) | ((r >> 32) & 0xfffff000);
    let min = (r & 255) | ((r >> 12) & 0xffffff00);
    require(
        m.file_type().is_block_device()
            && m.uid() == 0
            && read(format!("{sys}/dev")) == format!("{maj}:{min}")
            && !Path::new(&format!("{sys}/partition")).exists()
            && fs::read_dir(format!("{sys}/holders"))?.next().is_none(),
    )?;
    Ok((node, sys))
}
fn remove(id: u32) -> io::Result<()> {
    fs::write(format!("{CONTROL}/hot_remove"), id.to_string())
}
unsafe extern "C" {
    fn swapon(path: *const std::ffi::c_char, flags: i32) -> i32;
    fn swapoff(path: *const std::ffi::c_char) -> i32;
}
fn start(size: u32, codec: u32) -> io::Result<()> {
    let alg = match codec {
        0 => "lz4",
        1 => "zstd",
        _ => return require(false),
    };
    let mem = read("/proc/meminfo");
    let bytes = plan(kb(&mem, "MemTotal:"), kb(&mem, "MemAvailable:"), size)
        .ok_or(io::ErrorKind::OutOfMemory)?;
    require(OWN.load(Ordering::Relaxed) == NONE && swap_empty(&read("/proc/swaps")))?;
    if !Path::new(CONTROL).exists() {
        require(crate::run("/bin/modprobe", &["zram", "num_devices=0"]))?
    }
    // hot_add allocates one fresh index. Never reuse any pre-existing device.
    let id = fs::read_to_string(format!("{CONTROL}/hot_add"))?
        .trim()
        .parse::<u32>()
        .map_err(|_| io::ErrorKind::InvalidData)?;
    let result = (|| -> io::Result<()> {
        let (dev, sys) = identify(id)?;
        let path = std::ffi::CString::new(dev.as_str()).unwrap();
        require(read(format!("{sys}/disksize")) == "0")?;
        fs::write(format!("{sys}/comp_algorithm"), alg)?;
        fs::write(format!("{sys}/disksize"), bytes.to_string())?;
        require(read(format!("{sys}/disksize")) == bytes.to_string() && identify(id)?.0 == dev)?;
        require(crate::run("/bin/mkswap", &[&dev]))?;
        require(swap_empty(&read("/proc/swaps")) && identify(id)?.0 == dev)?;
        if unsafe { swapon(path.as_ptr(), 0) } != 0 {
            return Err(io::Error::last_os_error());
        }
        OWN.store(id, Ordering::Relaxed);
        Ok(())
    })();
    if result.is_err() {
        let _ = remove(id);
    }
    result
}
fn change_swap(value: u32) -> io::Result<()> {
    let id = OWN.load(Ordering::Relaxed);
    require(id != NONE && own_use(&read("/proc/swaps"), id).is_some())?;
    let old = read(SWAPPINESS)
        .parse::<u32>()
        .map_err(|_| io::ErrorKind::InvalidData)?;
    require(old <= 200 && matches!(value, 40 | 100 | 150))?;
    fs::write(SWAPPINESS, value.to_string())?;
    let _ = ORIGINAL.compare_exchange(NONE, old, Ordering::Relaxed, Ordering::Relaxed);
    require(read(SWAPPINESS) == value.to_string())
}
fn stop() -> io::Result<()> {
    let id = OWN.load(Ordering::Relaxed);
    require(
        id != NONE
            && own_use(&read("/proc/swaps"), id) == Some(0)
            && kb(&read("/proc/meminfo"), "MemAvailable:") >= 1024 * MIB,
    )?;
    let dev = std::ffi::CString::new(identify(id)?.0).unwrap();
    let prev = ORIGINAL.load(Ordering::Relaxed);
    if prev != NONE {
        fs::write(SWAPPINESS, prev.to_string())?;
        ORIGINAL.store(NONE, Ordering::Relaxed);
    }
    if unsafe { swapoff(dev.as_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    OWN.store(NONE, Ordering::Relaxed);
    remove(id)
}
#[no_mangle]
extern "C" fn recovery_ram_apply(b: &mut Backend, op: u32, a: u32, c: u32) -> i32 {
    // The next terminal's limit does not change any live tmpfs or swap.
    if op==0 && a<=2 && std::process::id()==1 && b.touched && !b.layout_frozen
        && crate::repair::local_allowed() && b.preferences_session() {
        WORK.store(a, Ordering::Relaxed);
        return 0;
    }
    if std::process::id() != 1
        || !b.touched
        || b.layout_frozen
        || ((b.sharing || b.repair_active) && !b.network_active)
        || b.fs_job.is_some()
        || b.serial.is_some()
        || b.terminal.is_some()
        || b.adb.is_some()
        || (!b.network_active && b.offline_child.is_some())
        || b.session.is_some()
        || (!b.network_active && b.file_user.is_none())
        || !crate::repair::local_allowed()
        || !b.preferences_session()
    {
        return 9;
    }
    let result = match op {
        1 => start(a, c),
        2 => stop(),
        3 => change_swap(a),
        _ => return 9,
    };
    if result.is_ok() {
        0
    } else {
        4
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn policy_bounds() {
        assert_eq!(ceiling(8 << 30, 0), Some(7 << 30));
        assert_eq!(ceiling(8 << 30, 1), Some(512 * MIB));
        assert_eq!(ceiling(2 << 30, 2), Some(1 << 30));
        assert_eq!(ceiling(1039 * MIB, 0), None);
        assert_eq!(ceiling(8 << 30, 3), None);
        assert_eq!(plan(16 << 30, 8 << 30, 2), Some(4 << 30));
        assert_eq!(plan(8 << 30, 1535 * MIB, 1), None);
        assert_eq!(plan(4 << 30, 2 << 30, 3), None);
    }
    #[test]
    fn swap_ownership_and_pressure() {
        let h = "Filename Type Size Used Priority";
        assert!(swap_empty(h));
        assert!(!swap_empty(""));
        assert!(!swap_empty(&format!("{h}\n/dev/sda1 partition 487 0 -1")));
        let s = format!("{h}\n/dev/zram4 partition 1024 10 -1");
        assert_eq!(own_use(&s, 4), Some(10));
        assert_eq!(own_use(&s, 0), None);
        assert_eq!(
            own_use(&format!("{s}\n/dev/sda partition 100 0 -2"), 4),
            None
        );
        assert_eq!(pressure("some avg10=0.15 avg60=0.00 total=15", "some"), 15);
        assert_eq!(pressure("", "full"), u64::MAX);
        assert_eq!(recovery_ram_apply(&mut Backend::default(), 0, 1, 0), 9);
    }
}

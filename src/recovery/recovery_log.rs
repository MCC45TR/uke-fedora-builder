// SPDX-License-Identifier: MIT
//! Uke Recovery's own persistent log on the persist partition.
//!
//! One fixed 1 MiB file, persist/uke-linux-recovery/logs/recovery.log, holds
//! eight 128 KiB slots. Each Recovery boot owns one slot and replaces only the
//! oldest. Events stay in RAM and are written at a few milestones, so a
//! repeating condition never turns into a stream of writes. Persist is mounted
//! only for the duration of a write and only inside the Recovery directory.
use std::{
    fs::{self, DirBuilder, File, OpenOptions},
    io::{self, Read},
    os::unix::fs::{DirBuilderExt, FileExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicI32, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};

pub(crate) const FILE_SIZE: usize = 1 << 20;
pub(crate) const SLOTS: usize = 8;
pub(crate) const SLOT: usize = FILE_SIZE / SLOTS;
const MAGIC: &str = "UKE-RECOVERY-LOG v1 seq=";
const DIR: &str = "uke-linux-recovery";
const LOGS: &str = "logs";
const NAME: &str = "recovery.log";
const MOUNT: &str = "/run/uke-persist";
const PERSIST_BYTES: u64 = 32 << 20;
const MAX_LINE: usize = 400;
const MAX_EVENTS: usize = 1200;
// Room kept for the closing lines of a full slot.
const RESERVE: usize = 2048;
#[cfg(target_arch = "aarch64")]
const NOFOLLOW: i32 = 0x8000;
#[cfg(not(target_arch = "aarch64"))]
const NOFOLLOW: i32 = 0x20000;

struct Event {
    at: u128,
    text: String,
    repeats: u32,
}

struct State {
    start: Instant,
    header: String,
    events: Vec<Event>,
    bytes: usize,
    dropped: u32,
    slot: Option<(usize, u64)>,
    disabled: bool,
}

static LOG: Mutex<Option<State>> = Mutex::new(None);

fn clean_text(text: &str) -> String {
    let mut out: String = text
        .chars()
        .map(|c| if c.is_control() && c != '\t' { ' ' } else { c })
        .collect();
    if out.len() > MAX_LINE {
        let mut end = MAX_LINE;
        while !out.is_char_boundary(end) {
            end -= 1;
        }
        out.truncate(end);
        out.push_str(" [cut]");
    }
    out
}

impl State {
    fn new(header: String) -> Self {
        State {
            start: Instant::now(),
            header: clean_text(&header),
            events: Vec::new(),
            bytes: 0,
            dropped: 0,
            slot: None,
            disabled: false,
        }
    }
    fn push(&mut self, text: &str) {
        let text = clean_text(text);
        if let Some(last) = self.events.last_mut() {
            if last.text == text {
                last.repeats = last.repeats.saturating_add(1);
                return;
            }
        }
        let cost = text.len() + 24;
        if self.events.len() >= MAX_EVENTS || self.bytes + cost > SLOT - RESERVE {
            self.dropped = self.dropped.saturating_add(1);
            return;
        }
        self.bytes += cost;
        let at = self.start.elapsed().as_millis();
        self.events.push(Event { at, text, repeats: 1 });
    }
    fn render(&self, seq: u64, reason: &str) -> Vec<u8> {
        let mut text = format!("{MAGIC}{seq}\n{}\n", self.header);
        for e in &self.events {
            text.push_str(&format!("+{}ms {}", e.at, e.text));
            if e.repeats > 1 {
                text.push_str(&format!(" (x{})", e.repeats));
            }
            text.push('\n');
        }
        if self.dropped > 0 {
            text.push_str(&format!("{} further events not kept, slot full\n", self.dropped));
        }
        text.push_str(&format!(
            "+{}ms written: {}\n",
            self.start.elapsed().as_millis(),
            clean_text(reason)
        ));
        let mut bytes = text.into_bytes();
        bytes.truncate(SLOT);
        bytes.resize(SLOT, 0);
        bytes
    }
}

/// Start the log for this boot. Later calls are ignored.
pub(crate) fn begin(header: String) {
    let mut log = LOG.lock().unwrap_or_else(|e| e.into_inner());
    if log.is_none() {
        *log = Some(State::new(header));
    }
}

/// Keep one event in RAM. Identical consecutive events are counted, not repeated.
pub(crate) fn note(text: &str) {
    if let Some(s) = LOG.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
        s.push(text);
    }
}

static READY: AtomicBool = AtomicBool::new(false);
static STAGE: Mutex<String> = Mutex::new(String::new());
static MOUNT_ERRNO: AtomicI32 = AtomicI32::new(0);

// Only fixed, non-identifying boot and radio status events reach USB.
pub(crate) fn diagnostics() -> String {
    let state = LOG.lock().unwrap_or_else(|e|e.into_inner());
    let Some(log)=state.as_ref() else {return String::new()};
    let mut rows=log.events.iter().rev().filter(|e|
        ["handoff:", "modules:", "SSC ", "ADSP firmware ", "PMIC counter ", "adsp=", "network session ", "Wi-Fi ", "USB mode=", "cpu policies=", "display ready on "]
            .iter().any(|p| e.text.starts_with(p))).take(24)
        .map(|e|format!("+{}ms {}",e.at,e.text)).collect::<Vec<_>>();
    rows.reverse();
    rows.join("\n")
}

/// Live kernel log only; never touches the Recovery log or its lock.
pub(crate) fn kmsg(text: &str) {
    use std::io::Write;
    if let Ok(mut f) = OpenOptions::new().write(true).open("/dev/kmsg") {
        let _ = writeln!(f, "Uke Recovery: {}", clean_text(text));
    }
}

/// What Recovery is doing now, for the watchdog record.
pub(crate) fn stage(text: &str) {
    let mut s = STAGE.lock().unwrap_or_else(|e| e.into_inner());
    s.clear();
    s.push_str(&clean_text(text));
}

/// The interface drew its first frame; the watchdog stands down.
pub(crate) fn ready() {
    READY.store(true, Ordering::SeqCst);
}

// Conditions that can clear later in the same boot: retry at the next milestone.
fn retryable(why: &str) -> bool {
    matches!(
        why,
        "superblock unreadable" | "persist already mounted" | "mount point unavailable" | "persist mount failed"
    )
}

fn flush_locked(s: &mut State, reason: &str) -> Result<(), String> {
    if s.disabled {
        return Err(String::new());
    }
    stage(&format!("writing log: {reason}"));
    let dev = persist_device(Path::new("/sys/class/block"));
    flush_to(s, reason, dev)
}

fn flush_to(s: &mut State, reason: &str, dev: Option<String>) -> Result<(), String> {
    let Some(dev) = dev else {
        s.push("log: persist partition not available");
        return Err(String::new());
    };
    let result = with_mounted(&dev, |root| {
        let file = open_log(root, 0)?;
        if s.slot.is_none() { remember_boots(&file); }
        let (index, seq) = match s.slot {
            Some(v) => v,
            None => choose_slot(&file)?,
        };
        write_slot(&file, index, &s.render(seq, reason))?;
        Ok((index, seq))
    });
    match result {
        Ok(slot) => {
            s.slot = Some(slot);
            Ok(())
        }
        Err(why) if retryable(why) => {
            let errno = MOUNT_ERRNO.swap(0, Ordering::SeqCst);
            let text = format!("log: not written ({why}, errno {errno}), retrying at the next step");
            s.push(&text);
            Err(text)
        }
        Err(why) => {
            // A refusal: stop touching persist for the rest of this boot.
            s.disabled = true;
            let text = format!("log: not written ({why}), logging stopped for this boot");
            s.push(&text);
            Err(text)
        }
    }
}

/// Write the current slot to persist. Failures never stop Recovery.
pub(crate) fn flush(reason: &str) -> bool {
    let result = {
        let mut log = LOG.lock().unwrap_or_else(|e| e.into_inner());
        let Some(s) = log.as_mut() else { return false };
        flush_locked(s, reason)
    };
    // The lock is released before anything else is logged.
    match result {
        Ok(()) => true,
        Err(text) => {
            if !text.is_empty() {
                kmsg(&text);
            }
            false
        }
    }
}

// DRM attributes can wait for the same driver that stalled the first frame.
// Only disposable diagnostics belong here. A timed-out worker may still
// finish later. Never run a log flush or a mount of user storage this way.
pub(crate) fn bounded_diagnostic<T: Send + 'static>(
    limit: Duration,
    collect: impl FnOnce() -> T + Send + 'static,
) -> Option<T> {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    std::thread::Builder::new().name("boot-diagnostic".into()).spawn(move || {
        let _ = tx.send(collect());
    }).ok()?;
    rx.recv_timeout(limit).ok()
}

fn bounded_display_lines(reason: String) -> Vec<String> {
    bounded_diagnostic(Duration::from_secs(2), move || {
        kmsg(&reason);
        display_lines()
    }).unwrap_or_else(|| vec!["E_BOOT_DISPLAY_PROBE: display diagnostics unavailable".into()])
}

/// Restart to Fedora if the interface has not drawn within `limit`, so a
/// hang before the first frame neither needs a forced restart nor loses
/// the record of where Recovery stopped.
pub(crate) fn watchdog(limit: Duration) -> bool {
    let started = Instant::now();
    std::thread::Builder::new().name("watchdog".into()).spawn(move || {
        std::thread::sleep(limit);
        if READY.load(Ordering::SeqCst) {
            return;
        }
        let stage = STAGE.try_lock().map(|s| s.clone()).unwrap_or_default();
        let head = format!(
            "watchdog: no interface after {} s, stage: {}",
            started.elapsed().as_secs(),
            if stage.is_empty() { "unknown" } else { &stage }
        );
        let lines = bounded_display_lines(head.clone());
        if READY.load(Ordering::SeqCst) {
            return;
        }
        // The main thread may be stuck while holding the log lock.
        let until = Instant::now() + Duration::from_secs(10);
        loop {
            if let Ok(mut log) = LOG.try_lock() {
                if let Some(s) = log.as_mut() {
                    s.push(&head);
                    for line in &lines {
                        s.push(line);
                    }
                    let _ = flush_locked(s, "watchdog, restarting to Fedora");
                }
                break;
            }
            if Instant::now() >= until {
                break;
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        if !READY.load(Ordering::SeqCst) {
            unsafe {
                crate::sync();
                crate::reboot(0x01234567);
            }
        }
    }).is_ok()
}

fn uevent_field<'a>(values: &'a str, name: &str) -> Option<&'a str> {
    values.lines().find_map(|s| s.strip_prefix(name))
}

/// The single UFS partition labelled persist with the measured 32 MiB size.
pub(crate) fn persist_device(class: &Path) -> Option<String> {
    let ufs = Path::new("/sys/devices/platform/soc/1d84000.ufshc");
    let mut found = None;
    for entry in fs::read_dir(class).ok()? {
        let path = entry.ok()?.path();
        let Ok(values) = fs::read_to_string(path.join("uevent")) else { continue };
        if uevent_field(&values, "PARTNAME=") != Some("persist") {
            continue;
        }
        let node = path.canonicalize().ok()?;
        let name = uevent_field(&values, "DEVNAME=")?;
        let sectors: u64 = crate::read(node.join("size")).parse().ok()?;
        let live = class == Path::new("/sys/class/block");
        let block = || {
            use std::os::unix::fs::FileTypeExt;
            fs::symlink_metadata(format!("/dev/{name}")).is_ok_and(|m| m.file_type().is_block_device())
        };
        if (live && (!node.starts_with(ufs) || !block()))
            || uevent_field(&values, "DEVTYPE=") != Some("partition")
            || !name.starts_with("sd")
            || name.contains('/')
            || sectors * 512 != PERSIST_BYTES
            || fs::read_dir(node.join("holders")).ok()?.next().is_some()
            || found.replace(format!("/dev/{name}")).is_some()
        {
            return None;
        }
    }
    found
}

/// UFS partitions appear asynchronously after ufs-qcom loads. Wait briefly.
pub(crate) fn wait_for_persist(limit_ms: u64) -> bool {
    let start = Instant::now();
    loop {
        if persist_device(Path::new("/sys/class/block")).is_some() {
            note(&format!("log: persist ready after {} ms", start.elapsed().as_millis()));
            return true;
        }
        if start.elapsed().as_millis() as u64 >= limit_ms {
            note(&format!("log: persist not found within {limit_ms} ms"));
            return false;
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
}

/// Accept a clean ext4, or one whose only pending work is a journal left by
/// an interrupted Recovery write (last mounted here). Errors and orphans refuse.
pub(crate) fn ext4_writable(sb: &[u8; 256]) -> bool {
    let state = u16::from_le_bytes([sb[58], sb[59]]);
    let recover = sb[96] & 4 != 0;
    let last = &sb[136..200];
    let ours = last.starts_with(MOUNT.as_bytes()) && last[MOUNT.len()] == 0;
    sb[56..58] == [0x53, 0xef]
        && state & !1 == 0
        && sb[102] & 1 == 0
        && sb[232..236] == [0; 4]
        && (if recover { ours } else { state == 1 })
}

fn mounted_at(target: &str) -> bool {
    crate::read("/proc/self/mountinfo")
        .lines()
        .any(|l| l.split_ascii_whitespace().nth(4) == Some(target))
}

fn with_mounted<T>(
    dev: &str,
    write: impl FnOnce(&Path) -> Result<T, &'static str>,
) -> Result<T, &'static str> {
    let mut sb = [0u8; 256];
    File::open(dev)
        .and_then(|f| f.read_exact_at(&mut sb, 1024))
        .map_err(|_| "superblock unreadable")?;
    if !ext4_writable(&sb) {
        return Err("persist filesystem not clean");
    }
    if mounted_at(MOUNT) {
        return Err("persist already mounted");
    }
    DirBuilder::new()
        .mode(0o700)
        .recursive(true)
        .create(MOUNT)
        .map_err(|_| "mount point unavailable")?;
    // MS_NOSUID | MS_NODEV | MS_NOEXEC | MS_NOATIME
    if !crate::mount_fs(dev, MOUNT, "ext4", 2 | 4 | 8 | 1024, "errors=remount-ro") {
        MOUNT_ERRNO.store(io::Error::last_os_error().raw_os_error().unwrap_or(0), Ordering::SeqCst);
        return Err("persist mount failed");
    }
    let same = fs::metadata(MOUNT)
        .is_ok_and(|m| fs::metadata(dev).is_ok_and(|d| d.rdev() == m.dev()));
    let result = if same { write(Path::new(MOUNT)) } else { Err("persist mount mismatch") };
    unsafe {
        crate::sync();
        if crate::umount(c"/run/uke-persist".as_ptr()) != 0 {
            return Err("persist unmount failed");
        }
    }
    result
}

fn free_bytes(path: &Path) -> u64 {
    unsafe extern "C" {
        fn statvfs(path: *const std::ffi::c_char, buf: *mut u64) -> i32;
    }
    use std::os::unix::ffi::OsStrExt;
    let Ok(c) = std::ffi::CString::new(path.as_os_str().as_bytes()) else { return 0 };
    // glibc struct statvfs on LP64: f_bsize, f_frsize, f_blocks, f_bfree, f_bavail, ...
    let mut buf = [0u64; 16];
    if unsafe { statvfs(c.as_ptr(), buf.as_mut_ptr()) } != 0 {
        return 0;
    }
    buf[1].saturating_mul(buf[4])
}

fn private_dir(parent: &Path, name: &str, owner: u32, dev: u64) -> Result<PathBuf, &'static str> {
    let path = parent.join(name);
    match path.symlink_metadata() {
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            DirBuilder::new().mode(0o700).create(&path).map_err(|_| "log directory not created")?;
            File::open(parent).and_then(|d| d.sync_all()).map_err(|_| "log directory not synced")?;
        }
        Err(_) => return Err("log directory unreadable"),
        Ok(_) => {}
    }
    let m = path.symlink_metadata().map_err(|_| "log directory unreadable")?;
    if !m.is_dir() || m.uid() != owner || m.dev() != dev || m.mode() & 0o7777 != 0o700 {
        return Err("log directory has unexpected type or permissions");
    }
    Ok(path)
}

/// Open the fixed log file, creating the directories and a fully written
/// 1 MiB file on first use. Nothing outside uke-linux-recovery is touched.
pub(crate) fn open_log(root: &Path, owner: u32) -> Result<File, &'static str> {
    let top = root.symlink_metadata().map_err(|_| "persist root unreadable")?;
    if !top.is_dir() {
        return Err("persist root is not a directory");
    }
    let dir = private_dir(root, DIR, owner, top.dev())?;
    let logs = private_dir(&dir, LOGS, owner, top.dev())?;
    let path = logs.join(NAME);
    let check = |m: &fs::Metadata| {
        m.is_file()
            && m.nlink() == 1
            && m.uid() == owner
            && m.dev() == top.dev()
            && m.mode() & 0o7777 == 0o600
            && m.len() == FILE_SIZE as u64
    };
    if matches!(path.symlink_metadata(), Err(ref e) if e.kind() == io::ErrorKind::NotFound) {
        if free_bytes(&logs) < 4 * FILE_SIZE as u64 {
            return Err("not enough free space on persist");
        }
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(NOFOLLOW)
            .open(&path)
            .map_err(|_| "log file not created")?;
        // Allocate every block now so later writes never grow the file.
        let zero = vec![0u8; SLOT];
        for i in 0..SLOTS {
            file.write_all_at(&zero, (i * SLOT) as u64).map_err(|_| "log file not allocated")?;
        }
        file.sync_all().map_err(|_| "log file not synced")?;
        File::open(&logs).and_then(|d| d.sync_all()).map_err(|_| "log directory not synced")?;
    }
    let before = path.symlink_metadata().map_err(|_| "log file unreadable")?;
    if !check(&before) {
        return Err("log file has unexpected type, size or permissions");
    }
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .custom_flags(NOFOLLOW)
        .open(&path)
        .map_err(|_| "log file not opened")?;
    let m = file.metadata().map_err(|_| "log file unreadable")?;
    if !check(&m) || m.ino() != before.ino() {
        return Err("log file changed while opening");
    }
    Ok(file)
}

fn slot_seq(head: &[u8]) -> Option<u64> {
    let rest = head.strip_prefix(MAGIC.as_bytes())?;
    let digits: Vec<u8> = rest.iter().copied().take_while(u8::is_ascii_digit).collect();
    if digits.is_empty() || rest.get(digits.len()) != Some(&b'\n') {
        return None;
    }
    std::str::from_utf8(&digits).ok()?.parse().ok()
}

/// Use the first unused slot, otherwise replace the slot with the lowest sequence.
pub(crate) fn choose_slot(file: &File) -> Result<(usize, u64), &'static str> {
    let mut seqs = [None; SLOTS];
    for (i, seq) in seqs.iter_mut().enumerate() {
        let mut head = [0u8; 64];
        file.read_exact_at(&mut head, (i * SLOT) as u64).map_err(|_| "log file unreadable")?;
        *seq = slot_seq(&head);
    }
    let next = seqs.iter().flatten().max().map_or(1, |m| m + 1);
    let index = seqs
        .iter()
        .position(Option::is_none)
        .unwrap_or_else(|| (0..SLOTS).min_by_key(|&i| seqs[i]).unwrap_or(0));
    Ok((index, next))
}

pub(crate) fn write_slot(file: &File, index: usize, data: &[u8]) -> Result<(), &'static str> {
    if data.len() != SLOT || index >= SLOTS {
        return Err("log slot out of range");
    }
    let at = (index * SLOT) as u64;
    file.write_all_at(data, at).map_err(|_| "log write failed")?;
    file.sync_data().map_err(|_| "log sync failed")?;
    let mut back = vec![0u8; SLOT];
    file.read_exact_at(&mut back, at).map_err(|_| "log readback failed")?;
    if back != data {
        return Err("log readback differs");
    }
    Ok(())
}

/// All kept boots, oldest first, as text. Used by uke-recoveryctl recovery-log.
pub(crate) fn show(file: &mut File) -> io::Result<String> {
    let mut data = Vec::new();
    file.read_to_end(&mut data)?;
    if data.len() != FILE_SIZE {
        return Err(io::Error::other("unexpected log size"));
    }
    let mut slots: Vec<(u64, &[u8])> = data
        .chunks(SLOT)
        .filter_map(|c| slot_seq(&c[..64]).map(|s| (s, c)))
        .collect();
    slots.sort_by_key(|(s, _)| *s);
    let mut out = String::new();
    for (_, chunk) in slots {
        let end = chunk.iter().position(|&b| b == 0).unwrap_or(chunk.len());
        out.push_str(&String::from_utf8_lossy(&chunk[..end]));
        out.push('\n');
    }
    Ok(out)
}

/// Fedora side: read the log from the existing read-only persist mount.
pub(crate) fn show_installed() -> Result<String, String> {
    for root in ["/mnt/vendor/persist", "/persist", "/vendor/persist"] {
        let path = Path::new(root).join(DIR).join(LOGS).join(NAME);
        if let Ok(mut f) = OpenOptions::new().read(true).custom_flags(NOFOLLOW).open(&path) {
            return show(&mut f).map_err(|e| format!("{}: {e}", path.display()));
        }
    }
    Err("no Recovery log on persist yet".into())
}

pub(crate) const SENSITIVE: [&str; 15] = [
    "cmdline", "command line", "serial", "password", "token", "key=", "androidboot",
    "mac address", "uuid", "imei", "credential", "secret", "private", "ssid", "0x0000ffff",
];
const DISPLAY: [&str; 16] = [
    "drm", "mdss", "msm_dpu", "dsi", "o82", "dispcc", "aux_bridge", "hpd", "ktz8866",
    "backlight", "panel", "simpledrm", "probe deferral", "deferred", "dp_", "display module failed",
];

/// Display related kernel lines and every error-level line, newest kept,
/// sensitive lines dropped, each line at most once.
pub(crate) fn kernel_tail(raw: &[u8], limit: usize) -> Vec<String> {
    let text = String::from_utf8_lossy(raw);
    let mut selected: Vec<String> = Vec::new();
    for line in text.lines().rev() {
        if line.len() > MAX_LINE || line.chars().any(char::is_control) {
            continue;
        }
        let lower = line.to_ascii_lowercase();
        if SENSITIVE.iter().any(|v| lower.contains(v)) {
            continue;
        }
        let level = line
            .strip_prefix('<')
            .and_then(|r| r.split_once('>'))
            .and_then(|(n, _)| n.parse::<u32>().ok())
            .map(|n| n & 7);
        let body = line.split_once('>').map_or(line, |(_, b)| b).trim_start();
        let message = body.split_once("] ").map_or(body, |(_, m)| m);
        if (level.is_some_and(|l| l <= 3) || DISPLAY.iter().any(|v| lower.contains(v)))
            && !selected.iter().any(|s| s.split_once("] ").map_or(s.as_str(), |(_, m)| m) == message)
        {
            selected.push(line.to_owned());
            if selected.len() == limit {
                break;
            }
        }
    }
    selected.reverse();
    selected
}

fn snippet(path: &Path, limit: u64) -> String {
    let mut data = Vec::new();
    if File::open(path).and_then(|f| f.take(limit).read_to_end(&mut data)).is_err() {
        return "unavailable".into();
    }
    String::from_utf8_lossy(&data).trim().to_string()
}

/// What the kernel saw when the panel did not come up. Collected without
/// the log lock so the watchdog can use it while the main thread is stuck.
fn display_lines() -> Vec<String> {
    let mut out = Vec::new();
    unsafe extern "C" {
        fn klogctl(action: i32, buffer: *mut u8, len: i32) -> i32;
    }
    if let Ok(entries) = fs::read_dir("/sys/class/drm") {
        let mut names: Vec<String> = entries
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .filter(|n| n.starts_with("card") && n.len() < 64)
            .collect();
        names.sort();
        if names.is_empty() {
            out.push("drm: no DRM devices registered".into());
        }
        for name in names.iter().take(24) {
            let p = Path::new("/sys/class/drm").join(name);
            if name.contains('-') {
                out.push(format!(
                    "drm: {name} status={} enabled={} dpms={}",
                    snippet(&p.join("status"), 32),
                    snippet(&p.join("enabled"), 32),
                    snippet(&p.join("dpms"), 32)
                ));
            } else {
                let dev = p.join("device").canonicalize().ok();
                let drv = p.join("device/driver").canonicalize().ok();
                let base = |o: Option<PathBuf>| {
                    o.and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
                        .unwrap_or_else(|| "?".into())
                };
                out.push(format!("drm: {name} device={} driver={}", base(dev), base(drv)));
            }
        }
    }
    if let Ok(entries) = fs::read_dir("/sys/class/backlight") {
        for e in entries.flatten().take(4) {
            let p = e.path();
            out.push(format!(
                "backlight: {} brightness={} actual={} max={} bl_power={}",
                e.file_name().to_string_lossy(),
                snippet(&p.join("brightness"), 16),
                snippet(&p.join("actual_brightness"), 16),
                snippet(&p.join("max_brightness"), 16),
                snippet(&p.join("bl_power"), 16)
            ));
        }
    }
    let mounted = crate::mount_fs("debugfs", "/sys/kernel/debug", "debugfs", 15, "");
    let deferred = snippet(Path::new("/sys/kernel/debug/devices_deferred"), 8192);
    if mounted {
        unsafe {
            crate::umount(c"/sys/kernel/debug".as_ptr());
        }
    }
    if deferred.is_empty() {
        out.push("deferred probes: none".into());
    }
    for line in deferred.lines().take(40) {
        out.push(format!("deferred probe: {line}"));
    }
    // SYSLOG_ACTION_READ_ALL reads the ring without clearing it.
    let mut data = vec![0u8; 262144];
    let got = unsafe { klogctl(3, data.as_mut_ptr(), data.len() as i32) };
    if got <= 0 {
        out.push("kernel log unavailable".into());
        return out;
    }
    for line in kernel_tail(&data[..got as usize], 80) {
        out.push(format!("kernel: {line}"));
    }
    out
}

/// What the kernel saw when the panel did not come up, as log events.
pub(crate) fn display_failure() {
    for line in bounded_display_lines("E_BOOT_PANEL: panel initialization failed".into()) {
        note(&line);
    }
}

#[no_mangle]
extern "C" fn recovery_log_note(text: *const std::ffi::c_char) {
    if !text.is_null() {
        note(&unsafe { std::ffi::CStr::from_ptr(text) }.to_string_lossy());
    }
}

#[no_mangle]
extern "C" fn recovery_log_flush(reason: *const std::ffi::c_char) {
    if !reason.is_null() {
        flush(&unsafe { std::ffi::CStr::from_ptr(reason) }.to_string_lossy());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{symlink, PermissionsExt};

    #[test]
    fn boot_diagnostics_return_results_and_abandon_stalled_reads() {
        use std::sync::mpsc;
        assert_eq!(bounded_diagnostic(Duration::from_secs(3), || 17), Some(17));
        let (release, blocked) = mpsc::channel::<()>();
        let (done, finished) = mpsc::channel();
        let result = bounded_diagnostic(Duration::from_millis(50), move || {
            let _ = blocked.recv_timeout(Duration::from_secs(5));
            let _ = done.send(());
        });
        assert!(result.is_none());
        release.send(()).unwrap();
        finished.recv_timeout(Duration::from_secs(3)).unwrap();
    }

    fn scratch(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("uke-rlog-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir(&root).unwrap();
        root
    }

    #[test]
    fn accepts_clean_or_own_journal_only() {
        let mut sb = [0u8; 256];
        sb[56..60].copy_from_slice(&[0x53, 0xef, 1, 0]);
        assert!(ext4_writable(&sb));
        for (at, mask) in [(56, 1), (57, 1), (58, 2), (58, 4), (102, 1), (232, 1)] {
            sb[at] ^= mask;
            assert!(!ext4_writable(&sb), "{at}:{mask}");
            sb[at] ^= mask;
        }
        // Journal pending from another mounter: refuse. From Recovery: replay is ours.
        sb[96] |= 4;
        sb[136..136 + 22].copy_from_slice(b"/tmp/uke-ui-store-abcd");
        assert!(!ext4_writable(&sb));
        sb[136..200].fill(0);
        sb[136..136 + MOUNT.len()].copy_from_slice(MOUNT.as_bytes());
        assert!(ext4_writable(&sb));
        sb[136 + MOUNT.len()] = b'x';
        assert!(!ext4_writable(&sb));
        sb[136 + MOUNT.len()] = 0;
        sb[58] = 0;
        assert!(ext4_writable(&sb));
        sb[96] &= !4;
        assert!(!ext4_writable(&sb));
    }

    #[test]
    fn creates_private_tree_once_and_touches_nothing_else() {
        let root = scratch("tree");
        let uid = root.metadata().unwrap().uid();
        fs::create_dir(root.join("sensors")).unwrap();
        fs::write(root.join("sensors/cal.bin"), b"calibration").unwrap();
        let file = open_log(&root, uid).unwrap();
        assert_eq!(file.metadata().unwrap().len(), FILE_SIZE as u64);
        let dir = root.join(DIR);
        assert_eq!(dir.metadata().unwrap().mode() & 0o7777, 0o700);
        assert_eq!(dir.join(LOGS).metadata().unwrap().mode() & 0o7777, 0o700);
        let ino = file.metadata().unwrap().ino();
        drop(file);
        assert_eq!(open_log(&root, uid).unwrap().metadata().unwrap().ino(), ino);
        assert_eq!(fs::read(root.join("sensors/cal.bin")).unwrap(), b"calibration");
        let mut names: Vec<_> = fs::read_dir(&root).unwrap().map(|e| e.unwrap().file_name()).collect();
        names.sort();
        assert_eq!(names, ["sensors", DIR]);
        assert!(open_log(&root, uid.wrapping_add(1)).is_err());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn refuses_links_wrong_modes_and_sizes() {
        let root = scratch("refuse");
        let uid = root.metadata().unwrap().uid();
        let elsewhere = scratch("elsewhere");
        symlink(&elsewhere, root.join(DIR)).unwrap();
        assert!(open_log(&root, uid).is_err());
        assert_eq!(fs::read_dir(&elsewhere).unwrap().count(), 0);
        fs::remove_file(root.join(DIR)).unwrap();
        drop(open_log(&root, uid).unwrap());
        let path = root.join(DIR).join(LOGS).join(NAME);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(open_log(&root, uid).is_err());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        fs::hard_link(&path, root.join("second")).unwrap();
        assert!(open_log(&root, uid).is_err());
        fs::remove_file(root.join("second")).unwrap();
        OpenOptions::new().write(true).open(&path).unwrap().set_len(4096).unwrap();
        assert!(open_log(&root, uid).is_err());
        fs::remove_file(&path).unwrap();
        symlink(elsewhere.join("x"), &path).unwrap();
        assert!(open_log(&root, uid).is_err());
        assert!(!elsewhere.join("x").exists());
        fs::remove_file(&path).unwrap();
        fs::set_permissions(root.join(DIR), fs::Permissions::from_mode(0o755)).unwrap();
        assert!(open_log(&root, uid).is_err());
        fs::remove_dir_all(&root).unwrap();
        fs::remove_dir_all(&elsewhere).unwrap();
    }

    #[test]
    fn ninth_boot_replaces_only_the_oldest_slot() {
        let root = scratch("ring");
        let uid = root.metadata().unwrap().uid();
        let file = open_log(&root, uid).unwrap();
        for boot in 1..=SLOTS as u64 {
            let (i, seq) = choose_slot(&file).unwrap();
            assert_eq!((i as u64 + 1, seq), (boot, boot));
            write_slot(&file, i, &State::new(format!("boot {boot}")).render(seq, "test")).unwrap();
        }
        let before = {
            let mut v = vec![0; FILE_SIZE];
            file.read_exact_at(&mut v, 0).unwrap();
            v
        };
        let (i, seq) = choose_slot(&file).unwrap();
        assert_eq!((i, seq), (0, 9));
        write_slot(&file, i, &State::new("boot 9".into()).render(seq, "test")).unwrap();
        let mut after = vec![0; FILE_SIZE];
        file.read_exact_at(&mut after, 0).unwrap();
        assert_eq!(after[SLOT..], before[SLOT..]);
        assert_eq!(choose_slot(&file).unwrap(), (1, 10));
        let text = show(&mut File::open(root.join(DIR).join(LOGS).join(NAME)).unwrap()).unwrap();
        let order: Vec<_> = text.lines().filter(|l| l.starts_with("boot ")).collect();
        assert_eq!(order, ["boot 2", "boot 3", "boot 4", "boot 5", "boot 6", "boot 7", "boot 8", "boot 9"]);
        assert!(write_slot(&file, SLOTS, &vec![0; SLOT]).is_err());
        assert!(write_slot(&file, 0, &[0; 16]).is_err());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn repeated_and_excess_events_stay_bounded() {
        let mut s = State::new("header".into());
        for _ in 0..100_000 {
            s.push("panel: card2 no connected DSI");
        }
        assert_eq!(s.events.len(), 1);
        assert_eq!(s.events[0].repeats, 100_000);
        for n in 0..100_000 {
            s.push(&format!("distinct event {n} {}", "x".repeat(300)));
        }
        assert!(s.events.len() <= MAX_EVENTS);
        assert!(s.dropped > 90_000);
        let page = s.render(7, "panel failure");
        assert_eq!(page.len(), SLOT);
        let text = String::from_utf8_lossy(&page);
        assert!(text.starts_with("UKE-RECOVERY-LOG v1 seq=7\nheader\n"));
        assert!(text.contains("(x100000)"));
        assert!(text.contains("further events not kept, slot full"));
        assert!(text.contains("written: panel failure"));
        s.push(&format!("long {}\u{7}", "y".repeat(2000)));
        assert!(s.events.last().is_none_or(|e| e.text.len() <= MAX_LINE + 6));
    }

    #[test]
    fn kernel_tail_keeps_errors_and_display_without_secrets_or_repeats() {
        let raw = "<6>[ 1.0] wifi ready\n<3>[ 1.1] ufs: link lost\n<6>[ 1.2] DRM: serial=123\n\
                   <6>[ 1.3] msm_dsi ae94000.dsi: dsi failed\n<5>[ 1.4] Kernel command line: drm.debug=1\n\
                   <6>[ 1.5] msm_dsi ae94000.dsi: dsi failed\n<4>[ 1.6] O82 probe deferred\n<4>[ 1.7] usb: warn only\n";
        assert_eq!(
            kernel_tail(raw.as_bytes(), 80),
            ["<3>[ 1.1] ufs: link lost", "<6>[ 1.5] msm_dsi ae94000.dsi: dsi failed", "<4>[ 1.6] O82 probe deferred"]
        );
        let many: String = (0..500).map(|n| format!("<3>[ {n}.0] error {n}\n")).collect();
        assert_eq!(kernel_tail(many.as_bytes(), 80).len(), 80);
    }

    // Host checks against real ext4 metadata, run by hand:
    // UKE_RLOG_SB=<superblock bytes 1024..1280> UKE_RLOG_SB_EXPECT=0|1
    #[test]
    #[ignore]
    fn real_ext4_superblock() {
        let sb: [u8; 256] = fs::read(std::env::var("UKE_RLOG_SB").unwrap()).unwrap().try_into().unwrap();
        assert_eq!(ext4_writable(&sb), std::env::var("UKE_RLOG_SB_EXPECT").unwrap() == "1");
    }
    // UKE_RLOG_ROOT=<mounted ext4 directory> UKE_RLOG_BOOTS=<n>
    #[test]
    #[ignore]
    fn real_ext4_boots() {
        let root = PathBuf::from(std::env::var("UKE_RLOG_ROOT").unwrap());
        let uid = root.metadata().unwrap().uid();
        let boots: u64 = std::env::var("UKE_RLOG_BOOTS").unwrap().parse().unwrap();
        for _ in 0..boots {
            let file = open_log(&root, uid).unwrap();
            let (i, seq) = choose_slot(&file).unwrap();
            let mut s = State::new(format!("host boot {seq}"));
            s.push("panel: card2 no connected DSI");
            write_slot(&file, i, &s.render(seq, "host test")).unwrap();
        }
        let text = show(&mut File::open(root.join(DIR).join(LOGS).join(NAME)).unwrap()).unwrap();
        print!("{text}");
    }

    // ARM64 VM check of the real mount path, run as PID 1 with /dev/vda
    // holding a persist-like ext4 image. UKE_RLOG_VM=boot writes three
    // boots; UKE_RLOG_VM=cut powers off while persist is still mounted.
    #[test]
    #[ignore]
    fn vm_mount_path() {
        unsafe extern "C" {
            fn reboot(cmd: i32) -> i32;
        }
        let mode = std::env::var("UKE_RLOG_VM").unwrap();
        for (what, at, kind) in [("proc", "/proc", "proc"), ("sysfs", "/sys", "sysfs"), ("devtmpfs", "/dev", "devtmpfs")] {
            let _ = fs::create_dir_all(at);
            // As Recovery does: nosuid only, so the device nodes stay usable.
            assert!(crate::mount_fs(what, at, kind, 2, ""), "{what}");
        }
        let dev = "/dev/vda";
        let boots = if mode == "cut" { 1 } else { 3 };
        for _ in 0..boots {
            let r = with_mounted(dev, |root| {
                let file = open_log(root, 0)?;
                let (i, seq) = choose_slot(&file)?;
                let mut s = State::new(format!("vm {mode} boot {seq}"));
                s.push("panel: card0 absent");
                write_slot(&file, i, &s.render(seq, "vm"))?;
                if mode == "cut" {
                    println!("CUT while mounted");
                    unsafe { reboot(0x4321fedcu32 as i32) };
                }
                Ok(())
            });
            assert_eq!(r, Ok(()));
            assert!(!mounted_at(MOUNT));
        }
        let mut sb = [0u8; 256];
        File::open(dev).unwrap().read_exact_at(&mut sb, 1024).unwrap();
        let last = String::from_utf8_lossy(&sb[136..200]).trim_end_matches('\0').to_string();
        println!("VM last_mounted={last} writable={}", ext4_writable(&sb));
        println!("PASS vm {mode}");
        unsafe { reboot(0x4321fedcu32 as i32) };
    }

    // 2.4.0 logged a failed write while holding the log lock and hung PID 1.
    #[test]
    fn failed_writes_release_the_lock_and_only_refusals_stop_logging() {
        let mut s = State::new("header".into());
        let missing = scratch("missing").join("dev").to_string_lossy().into_owned();
        let retry = flush_to(&mut s, "early", Some(missing)).unwrap_err();
        assert!(retry.contains("superblock unreadable") && retry.contains("retrying"));
        assert!(!s.disabled);
        let dirty = scratch("dirty");
        fs::write(dirty.join("dev"), vec![0u8; 4096]).unwrap();
        let refused = flush_to(&mut s, "later", Some(dirty.join("dev").to_string_lossy().into_owned())).unwrap_err();
        assert!(refused.contains("not clean") && refused.contains("stopped"));
        assert!(s.disabled);
        assert_eq!(flush_locked(&mut s, "after"), Err(String::new()));
        // flush() itself returns with the lock free, even on an error.
        begin("lock test".into());
        let done = std::sync::Arc::new(AtomicBool::new(false));
        let flag = done.clone();
        std::thread::spawn(move || {
            flush("lock test");
            note("after flush");
            flag.store(true, Ordering::SeqCst);
        });
        let until = Instant::now() + Duration::from_secs(10);
        while !done.load(Ordering::SeqCst) && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(done.load(Ordering::SeqCst), "flush or note did not return");
        assert!(LOG.try_lock().is_ok());
    }

    #[test]
    fn finds_only_a_single_persist_partition_of_the_measured_size() {
        let class = scratch("class");
        let add = |name: &str, label: &str, sectors: u64| {
            let p = class.join(name);
            fs::create_dir_all(p.join("holders")).unwrap();
            fs::write(p.join("uevent"), format!("DEVTYPE=partition\nPARTNAME={label}\nDEVNAME={name}\n")).unwrap();
            fs::write(p.join("size"), format!("{sectors}\n")).unwrap();
        };
        add("sdf6", "modemst1", 4096);
        assert!(persist_device(&class).is_none());
        add("sdf7", "persist", 65536);
        assert_eq!(persist_device(&class).as_deref(), Some("/dev/sdf7"));
        add("sde9", "persist", 65536);
        assert!(persist_device(&class).is_none());
        fs::remove_dir_all(class.join("sde9")).unwrap();
        fs::write(class.join("sdf7/size"), "65535\n").unwrap();
        assert!(persist_device(&class).is_none());
        fs::remove_dir_all(&class).unwrap();
    }
}

static BOOT_HISTORY: Mutex<String> = Mutex::new(String::new());
fn remember_boots(f:&File){
    let mut rows=Vec::new();
    // Reuse the already verified log descriptor. No extra mount or persist write.
    for i in 0..SLOTS {
        let mut buf=[0;512];
        if f.read_exact_at(&mut buf,(i*SLOT)as u64).is_err(){continue}
        let Some(seq)=slot_seq(&buf[..64]) else {continue};
        let text=String::from_utf8_lossy(&buf);
        let Some(header)=text.lines().nth(1).filter(|s|s.starts_with("Uke Recovery "))else{continue};
        let fields=header.split_ascii_whitespace().filter(|s|s.starts_with("kernel=")||matches!(*s,"slot=a"|"slot=b"|"slot=A"|"slot=B"|"slot=unknown")).filter(|s|s.len()<100&&s.bytes().all(|c|c.is_ascii_alphanumeric()||b"=.-_+".contains(&c))).collect::<Vec<_>>();
        rows.push((seq,format!("Recovery #{seq} {}",fields.join(" "))));
    }
    rows.sort();
    *BOOT_HISTORY.lock().unwrap_or_else(|e|e.into_inner())=rows.into_iter().map(|v|v.1).collect::<Vec<_>>().join("\n");
}
pub(crate) fn history()->String{
    let value=BOOT_HISTORY.lock().unwrap_or_else(|e|e.into_inner());
    if value.is_empty(){"No retained Recovery boots. For Fedora use journal last.".into()}else{value.clone()}
}
pub(crate) fn failed_modules()->String{
    let state=LOG.lock().unwrap_or_else(|e|e.into_inner());
    state.as_ref().map(|s|s.events.iter().filter(|e|e.text.starts_with("module ")&&e.text.ends_with(" failed")||e.text.starts_with("display module failed:")||e.text.starts_with("modules:")).map(|e|e.text.clone()).collect::<Vec<_>>().join("\n")).unwrap_or_default()
}

#[path = "persist_ui.rs"]
mod preferences;

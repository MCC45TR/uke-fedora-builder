// SPDX-License-Identifier: MIT
//! Fixed, read-only observations. Never open a caller-supplied path here.
use crate::{read, usb::diag};
use std::{
    fs::{self, File},
    io::{self, Read},
    os::unix::fs::{FileExt, FileTypeExt, MetadataExt},
    path::Path,
    sync::Mutex,
};
const UFS: &str = "/sys/devices/platform/soc/1d84000.ufshc";
fn invalid() -> io::Error {
    io::Error::other("unavailable or inconsistent evidence")
}
fn paths(dir: &str) -> Vec<std::path::PathBuf> {
    let mut v: Vec<_> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .take(512)
        .map(|e| e.path())
        .collect();
    v.sort();
    v
}
fn name(n: i32) -> &'static str {
    match n {
        1 => "A",
        2 => "B",
        _ => "unknown",
    }
}
fn next_slot(s: &str) -> &'static str {
    let (val, radix) = s.strip_prefix("0x").map_or((s, 10), |v| (v, 16));
    name(i32::from_str_radix(val, radix).unwrap_or(0))
}
pub fn status(slot: i32) -> String {
    format!(
        "current={} next={} running={} recovery={}",
        name(slot),
        next_slot(&read(format!("{UFS}/attributes/boot_lun_enabled"))),
        read("/proc/sys/kernel/osrelease"),
        crate::VERSION
    )
}
fn field(s: &str, k: &str) -> String {
    s.split_ascii_whitespace()
        .find_map(|w| w.strip_prefix(k))
        .filter(|w| {
            w.len() <= 80
                && w.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._,-+".contains(&b))
        })
        .unwrap_or("unknown")
        .into()
}
fn boot_reason() -> String {
    let cmd = read("/proc/cmdline");
    let cfg = read("/proc/bootconfig")
        .replace(" = ", "=")
        .replace('"', "");
    format!(
        "cmdline={} bootconfig={}",
        field(&cmd, "androidboot.bootreason="),
        field(&cfg, "androidboot.bootreason=")
    )
}
pub(super) fn block(label: &str) -> io::Result<File> {
    let mut found = None;
    for node in paths("/sys/class/block") {
        let info = read(node.join("uevent"));
        if !info
            .lines()
            .any(|l| l.strip_prefix("PARTNAME=") == Some(label))
        {
            continue;
        }
        let p = node.canonicalize()?;
        let dev = node.file_name().ok_or_else(invalid)?;
        if found.is_some()
            || !p.starts_with(UFS)
            || !p.join("partition").is_file()
            || p.file_name() != Some(dev)
        {
            return Err(invalid());
        }
        let path = Path::new("/dev").join(dev);
        let m = path.symlink_metadata()?;
        let r = m.rdev();
        let id = format!("{}:{}", (r >> 8) & 4095, (r & 255) | ((r >> 12) & 0xfff00));
        if !m.file_type().is_block_device()
            || read(p.join("dev")) != id
            || Path::new("/sys/dev/block").join(id).canonicalize()? != p
        {
            return Err(invalid());
        }
        let f = File::open(path)?;
        if f.metadata()?.rdev() != r {
            return Err(invalid());
        }
        found = Some(f);
    }
    found.ok_or_else(invalid)
}
fn word(h: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(h[at..at + 4].try_into().unwrap())
}
pub(super) fn kernel_len(h: &[u8; 4096]) -> io::Result<u64> {
    let size = word(h, 8);
    if !h.starts_with(b"ANDROID!")
        || !(3..=4).contains(&word(h, 40))
        || !(4096..=96 * 1024 * 1024 - 4096).contains(&size)
    {
        return Err(invalid());
    }
    Ok(size.into())
}
fn banner(bytes: &[u8]) -> Option<String> {
    let i = bytes.windows(14).position(|w| w == b"Linux version ")? + 14;
    let n = bytes[i..].iter().position(|b| b.is_ascii_whitespace())?;
    let s = std::str::from_utf8(&bytes[i..i + n]).ok()?;
    (n >= 3
        && n <= 96
        && s.starts_with(|c: char| c.is_ascii_digit())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".+-_".contains(&b)))
    .then(|| s.to_owned())
}
fn release(f: &File, n: u64) -> io::Result<String> {
    let mut offset = 0;
    let mut buf = vec![0; 262144];
    while offset < n {
        let count = (n - offset).min(buf.len() as u64) as usize;
        f.read_exact_at(&mut buf[..count], 4096 + offset)?;
        if let Some(s) = banner(&buf[..count]) {
            return Ok(s);
        }
        if count <= 128 {
            break;
        }
        offset += count as u64 - 128;
    }
    Err(invalid())
}
fn dtbo(f: File) -> io::Result<&'static str> {
    let mut h = [0; 32];
    f.read_exact_at(&mut h, 0)?;
    let be = |i: usize| u32::from_be_bytes(h[i..i + 4].try_into().unwrap()) as u64;
    let total = be(4);
    if !(32..=64 * 1024 * 1024).contains(&total) {
        return Err(invalid());
    }
    match be(0) {
        0xd7b7ab1e
            if be(8) == 32
                && be(12) == 32
                && (1..=4096).contains(&be(16))
                && be(20) >= 32
                && be(20) + be(12) * be(16) <= total =>
        {
            for i in 0..be(16) {
                let mut e = [0; 8];
                f.read_exact_at(&mut e, be(20) + 32 * i)?;
                let size = u32::from_be_bytes(e[..4].try_into().unwrap()) as u64;
                let off = u32::from_be_bytes(e[4..].try_into().unwrap()) as u64;
                if off < be(20) + 32 * be(16) || size < 40 || off + size > total {
                    return Err(invalid());
                }
                f.read_exact_at(&mut e, off)?;
                if !e.starts_with(&0xd00dfeedu32.to_be_bytes())
                    || u32::from_be_bytes(e[4..].try_into().unwrap()) as u64 > size
                {
                    return Err(invalid());
                }
            }
            Ok("table+FDT headers")
        }
        0xd00dfeed if total >= 40 => Ok("FDT header"),
        _ => Err(invalid()),
    }
}
fn inspect(suffix: &str, verify: bool) -> io::Result<String> {
    let mut f = block(&format!("boot_{suffix}"))?;
    let mut h = [0; 4096];
    f.read_exact(&mut h)?;
    let size = kernel_len(&h)?;
    let version = release(&f, size).unwrap_or_else(|_| "unknown".into());
    let mut info = format!(
        "kernel={version} boot=v{} ramdisk_bytes={}",
        word(&h, 40),
        word(&h, 12)
    );
    let r = block(&format!("recovery_{suffix}"))?;
    let mut rh = [0; 4096];
    r.read_exact_at(&mut rh, 0)?;
    if !rh.starts_with(b"ANDROID!") || word(&rh, 40) != 4 || word(&rh, 8) != 0 || word(&rh, 12) == 0
    {
        return Err(invalid());
    }
    info += &format!(" recovery=v4/{}B", word(&rh, 12));
    if verify {
        let pin = crate::deploy::kernel_record(f.take(size));
        let check = match pin {
            Ok(pin) if crate::deploy::recovery_digest(r).ok() == Some(pin) => "matched",
            Ok(_) => "FAILED",
            Err(_) => "unknown (no unique kernel pin)",
        };
        let overlay = block(&format!("dtbo_{suffix}"))
            .and_then(dtbo)
            .unwrap_or("unverified");
        info += &format!(" recovery_pin={check} dtbo={overlay}");
    }
    Ok(info)
}
pub fn slots(verify: bool) -> String {
    ["a", "b"]
        .map(|s| {
            format!(
                "{} {}",
                s.to_uppercase(),
                inspect(s, verify)
                    .unwrap_or_else(|_| "boot/recovery unavailable or invalid".into())
            )
        })
        .join("\n")
}
fn missing_modules() -> String {
    let list = read("/modules");
    if list.is_empty() {
        return "module manifest unavailable".into();
    }
    let startup: Vec<_> = list.lines().filter(|s| !s.is_empty() && *s != "zram").collect();
    let absent: Vec<_> = startup.iter().copied()
        .filter(|s| !s.is_empty() && !Path::new("/sys/module").join(s.replace('-', "_")).exists())
        .collect();
    format!(
        "{} of {} absent from sysfs: {}\n{}",
        absent.len(),
        startup.len(),
        absent.join(" "),
        crate::recovery_log::failed_modules()
    )
}
fn safe_line(s: &str) -> bool {
    let l = s.to_ascii_lowercase();
    !s.as_bytes().windows(17).any(|w| {
        w.iter().enumerate().all(|(i, b)| {
            if i % 3 == 2 {
                matches!(b, b':' | b'-')
            } else {
                b.is_ascii_hexdigit()
            }
        })
    }) && !crate::recovery_log::SENSITIVE.iter().any(|t| l.contains(t))
        && ![
            "passphrase",
            "authorization",
            "bearer ",
            "psk=",
            "root=",
            "user=",
            "/home/",
            "address=",
            "calibration",
            "persist/",
        ]
        .iter()
        .any(|t| l.contains(t))
        && !s.chars().any(char::is_control)
}
fn filtered(raw: &[u8], kind: &str) -> String {
    let text = String::from_utf8_lossy(raw);
    let mut lines = Vec::new();
    let mut bytes = 0;
    for s in text.lines().rev().filter(|s| safe_line(s)) {
        let l = s.to_ascii_lowercase();
        let include = match kind {
            "firmware" => {
                l.contains("firmware")
                    && ["failed", "not found", "missing", "error"]
                        .iter()
                        .any(|t| l.contains(t))
            }
            "disk" => {
                [
                    "ufs",
                    "blk_update",
                    "i/o error",
                    "ext4-fs",
                    "btrfs",
                    "nvme",
                    "buffer i/o",
                ]
                .iter()
                .any(|t| l.contains(t))
                    && ["fail", "error", "timeout", "abort", "reset"]
                        .iter()
                        .any(|t| l.contains(t))
            }
            "drivers" => [
                "deferred probe",
                "probe failed",
                "failed to probe",
                "no driver",
            ]
            .iter()
            .any(|t| l.contains(t)),
            _ => true,
        };
        if include && !s.is_empty() && s.len() <= 500 {
            bytes += s.len() + 1;
            if bytes > 6200 {
                break;
            }
            lines.push(s)
        }
    }
    lines.reverse();
    if lines.is_empty() {
        "no matching events in retained sample".into()
    } else {
        lines.join("\n")
    }
}
fn klog(kind: &str) -> String {
    kernel_sample().map_or_else(
        || "kernel log unavailable".into(),
        |raw| filtered(&raw, kind),
    )
}
fn kernel_sample() -> Option<Vec<u8>> {
    unsafe extern "C" {
        fn klogctl(action: i32, buffer: *mut u8, len: i32) -> i32;
    }
    let mut data = vec![0; 262144];
    let len = unsafe { klogctl(3, data.as_mut_ptr(), data.len() as i32) };
    if len <= 0 {
        return None;
    }
    data.truncate(len as usize);
    Some(data)
}
fn pstore() -> String {
    let mut data = Vec::new();
    for p in paths("/sys/fs/pstore")
        .into_iter()
        .filter(|p| {
            p.file_name().is_some_and(|n| {
                n.as_encoded_bytes().starts_with(b"dmesg-")
                    || n.as_encoded_bytes().starts_with(b"console-")
            })
        })
        .take(8)
    {
        if let Ok(file) = File::open(p) {
            let _ = file.take(65536).read_to_end(&mut data);
        }
    }
    if data.is_empty() {
        "pstore unavailable or empty".into()
    } else {
        filtered(&data, "panic")
    }
}
fn health() -> String {
    [
        "life_time_estimation_a",
        "life_time_estimation_b",
        "eol_info",
    ]
    .map(|f| {
        let value = read(format!("{UFS}/health_descriptor/{f}"));
        format!(
            "{f}={}",
            if value.is_empty() {
                "unavailable"
            } else {
                &value
            }
        )
    })
    .join(" ")
}
fn device_tree() -> String {
    let model = read("/sys/firmware/devicetree/base/model");
    let compat = read("/sys/firmware/devicetree/base/compatible").replace('\0', " ");
    format!("model={model} compatible={compat}")
}
fn kernel_config() -> io::Result<String> {
    // Read at most 2 MiB through the existing zlib dependency.
    #[link(name = "z")]
    unsafe extern "C" {
        fn gzopen(
            path: *const std::ffi::c_char,
            mode: *const std::ffi::c_char,
        ) -> *mut std::ffi::c_void;
        fn gzread(f: *mut std::ffi::c_void, p: *mut u8, n: u32) -> i32;
        fn gzclose(f: *mut std::ffi::c_void) -> i32;
    }
    let mut buf = vec![0; 2 << 20];
    let f = unsafe { gzopen(c"/proc/config.gz".as_ptr(), c"rb".as_ptr()) };
    if f.is_null() {
        return Err(io::Error::other(
            "running kernel does not expose /proc/config.gz",
        ));
    }
    let n = unsafe { gzread(f, buf.as_mut_ptr(), buf.len() as u32) };
    unsafe {
        gzclose(f);
    }
    if n <= 0 || n as usize == buf.len() {
        return Err(invalid());
    }
    let text = String::from_utf8_lossy(&buf[..n as usize]);
    Ok([
        "IKCONFIG",
        "IKCONFIG_PROC",
        "MODULES",
        "MODULE_SIG_FORCE",
        "BLK_DEV_INITRD",
        "PSTORE",
        "PSTORE_RAM",
        "DM_CRYPT",
        "FS_ENCRYPTION",
        "EXT4_FS",
        "BTRFS_FS",
        "SCSI_UFSHCD",
        "USB_GADGET",
        "IIO",
        "DRM_MSM",
        "RUST",
        "SECURITY_SELINUX",
    ]
    .map(|key| {
        text.lines()
            .find(|l| {
                l.starts_with(&format!("CONFIG_{key}="))
                    || *l == format!("# CONFIG_{key} is not set")
            })
            .unwrap_or("unknown")
            .to_owned()
    })
    .join("\n"))
}
fn diagnostic(topic: &str) -> String {
    diag::command(topic)
        .and_then(diag::report)
        .unwrap_or_else(|| "UNSUPPORTED".into())
}
const TESTS: &[&str] = &[
    "touch", "display", "buttons", "sensors", "rotation", "pen", "keyboard", "usb", "charging",
];
fn test(topic: &str) -> io::Result<String> {
    match topic {
        "all" => Ok(TESTS
            .iter()
            .map(|t| {
                format!(
                    "{t}: {}",
                    test(t)
                        .unwrap_or_else(|_| "UNSUPPORTED".into())
                        .chars()
                        .take(550)
                        .collect::<String>()
                )
            })
            .collect::<Vec<_>>()
            .join("\n")),
        "buttons" | "touch" | "pen" | "keyboard" => Ok(input_summary(topic)),
        "display" => Ok(diagnostic("display")),
        "sensors" | "rotation" | "usb" => Ok(diagnostic(topic)),
        "charging" => Ok(diagnostic("power")),
        _ => Err(io::Error::other("unknown hardware test")),
    }
}
// Only aggregate and explicitly selected non-identifying facts can be exported.
fn snapshot(slot: i32) -> Vec<String> {
    let count = |p: &str| paths(p).len();
    vec![
        format!("recovery={}", crate::VERSION),
        format!("slot={}", name(slot)),
        format!(
            "next={}",
            next_slot(&read(format!("{UFS}/attributes/boot_lun_enabled")))
        ),
        format!("battery={}", crate::battery()),
        format!("ufs={}", health()),
        format!("inputs={}", count("/sys/class/input")),
        format!("iio={}", count("/sys/bus/iio/devices")),
        format!("modules={}", count("/sys/module")),
        format!("pstore_records={}", count("/sys/fs/pstore")),
        format!("fedora_partition={}", crate::partition().is_some()),
        format!(
            "display_chain={}",
            crate::has_display_chain(&read("/modules"))
        ),
        format!("kernel={}", read("/proc/sys/kernel/osrelease")),
        format!(
            "module_failures={}",
            crate::recovery_log::failed_modules()
                .lines()
                .filter(|s| !s.starts_with("modules:"))
                .count()
        ),
        format!(
            "memory_available_kib={}",
            read("/proc/meminfo")
                .lines()
                .find_map(|s| s
                    .strip_prefix("MemAvailable:")?
                    .split_whitespace()
                    .next()?
                    .parse::<u64>()
                    .ok())
                .unwrap_or_default()
        ),
    ]
}
fn diff(old: &[String], new: &[String]) -> String {
    let changes: Vec<_> = old
        .iter()
        .zip(new)
        .filter(|(a, b)| a != b)
        .map(|(a, b)| format!("{a} -> {b}"))
        .collect();
    if changes.is_empty() {
        "no changes".into()
    } else {
        changes.join("\n")
    }
}
static REPORT: Mutex<Option<Vec<String>>> = Mutex::new(None);
pub fn run(slot: i32, a: &[&str]) -> io::Result<String> {
    Ok(match a {
        ["boot", "status"] => status(slot),
        ["boot", "reason"] => boot_reason(),
        ["boot", "history"] => crate::recovery_log::history(),
        ["boot", "timeline"] => crate::recovery_log::diagnostics(),
        ["boot", "panic"] | ["pstore"] => pstore(),
        ["boot", "list"] | ["kernel", "compare"] => slots(false),
        ["boot", "verify"] => format!("{}\n{}\n{}", status(slot), slots(true), missing_modules()),
        ["disk", "health"] => health(),
        ["disk", "errors"] => klog("disk"),
        ["modules", "failed"] => missing_modules(),
        ["drivers", "missing"] => klog("drivers"),
        ["firmware", "missing"] => klog("firmware"),
        ["dt", "info"] => device_tree(),
        ["kernel", "config"] => kernel_config()?,
        ["dmesg", args @ ..] => dmesg(args)?,
        ["partition", "scan"] => crate::partition::inspection::run(a, &mut None)?,
        ["inspect", args @ ..] => linux::inspect(args)?,
        ["report", "export"] => {
            let data = snapshot(slot);
            let text = data.join("\n");
            *REPORT.lock().unwrap_or_else(|e| e.into_inner()) = Some(data);
            text
        }
        ["report", "diff"] => {
            let old = REPORT.lock().unwrap_or_else(|e| e.into_inner());
            diff(
                old.as_ref()
                    .ok_or_else(|| io::Error::other("run report export first"))?,
                &snapshot(slot),
            )
        }
        ["test", topic] => test(topic)?,
        ["doctor"] | ["doctor", "--deep"] => {
            let mut s = format!(
                "{}\n{}\n{}\n{}\n{}",
                status(slot),
                device_tree(),
                snapshot(slot).join("\n"),
                missing_modules(),
                crate::recovery_log::diagnostics()
            );
            if slot == 0 {
                s.push_str("\nWARN current slot unknown. Check boot status before restart.")
            }
            if crate::battery() < 40 {
                s.push_str("\nWARN battery low or unavailable. Check charging before repairs.")
            }
            if !crate::has_display_chain(&read("/modules")) {
                s.push_str("\nWARN display chain incomplete. Check modules failed.")
            }
            if crate::recovery_log::failed_modules()
                .lines()
                .any(|s| !s.starts_with("modules:"))
            {
                s.push_str(
                    "\nWARN module failures recorded. Check firmware missing and drivers missing.",
                )
            }
            if a.len() == 2 {
                s+=&format!("\n{}\nStorage events: {}\nUse check packages and journal failed for offline Fedora.",slots(true),klog("disk"))
            }
            s
        }
        _ => linux::probe(a)?,
    })
}
#[test]
fn inspect_without_disclosing_secrets() {
    assert_eq!(
        filtered(b"password=a\nUFS error reset\nsecret=1\n\x1b[2J", "disk"),
        "UFS error reset"
    );
    assert_eq!(next_slot("0x02"), "B");
    assert_eq!(next_slot("2 1"), "unknown");
    assert_eq!(
        banner(b"xLinux version 7.4.0-21-senemos-development (test)").unwrap(),
        "7.4.0-21-senemos-development"
    );
    assert!(kernel_len(&[0; 4096]).is_err());
    assert_eq!(
        diff(&["slot=A".into()], &["slot=B".into()]),
        "slot=A -> slot=B"
    );
}

// No keystrokes, coordinates, scan codes or device identifiers are retained.
#[derive(Default)]
struct Sample {
    start: Option<std::time::Instant>,
    counts: [u32; 7],
    peak: i32,
    pressure: i32,
}
static SAMPLE: Mutex<Sample> = Mutex::new(Sample {
    start: None,
    counts: [0; 7],
    peak: 0,
    pressure: 0,
});
static CAPTURE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
#[no_mangle]
pub extern "C" fn recovery_sample(kind: i32, code: i32, value: i32) {
    use std::sync::atomic::Ordering::Relaxed;
    if !CAPTURE.load(Relaxed) {
        return;
    }
    let Ok(mut s) = SAMPLE.try_lock() else { return };
    if s.start.is_none_or(|v| v.elapsed().as_secs() >= 15) {
        CAPTURE.store(false, Relaxed);
        return;
    }
    let n = match (kind, code, value) {
        (3, 57, 0..) => 0,
        (3, 47, 0..) => {
            s.peak = s.peak.max(value.saturating_add(1));
            return;
        }
        (1, 114..=116, 1) => 1,
        (1, 320 | 321 | 331 | 332, 1) => 2,
        (3, 24, 0..) => {
            s.pressure = s.pressure.max(value);
            3
        }
        (1, 1..=111, 1) => 4,
        (2, 0 | 1, _) => 5,
        (1, 272 | 273, 1) => 6,
        _ => return,
    };
    s.counts[n] = s.counts[n].saturating_add(1);
}
fn input_summary(topic: &str) -> String {
    let mut sample = SAMPLE.lock().unwrap_or_else(|e| e.into_inner());
    let mut s = std::mem::take(&mut *sample);
    let elapsed = s.start.map(|t| t.elapsed().as_secs()).unwrap_or(0);
    let text = match topic {
        "touch" => format!("contacts={} highest_slot_count={}", s.counts[0], s.peak),
        "buttons" => format!("volume/power presses={}", s.counts[1]),
        "pen" => format!(
            "tools/buttons={} pressure_samples={} max_pressure={}",
            s.counts[2], s.counts[3], s.pressure
        ),
        _ => format!(
            "keys={} pointer_moves={} clicks={}",
            s.counts[4], s.counts[5], s.counts[6]
        ),
    };
    let done = elapsed >= 15;
    if done || s.start.is_none() {
        s = Sample {
            start: Some(std::time::Instant::now()),
            ..Default::default()
        }
    }
    *sample = s;
    CAPTURE.store(true, std::sync::atomic::Ordering::Relaxed);
    format!(
        "{text} ({}s). Exercise the device and repeat within 15s. Zero events are inconclusive.",
        elapsed.min(15)
    )
}

#[path = "diag_linux.rs"]
mod linux;
pub(crate) fn inspect_command(cmd: &str, args: &[&str]) -> bool {
    linux::supports(cmd, args)
}
pub(crate) fn valid_inspection(a: &[&str]) -> bool {
    matches!(
        a,
        ["lsmod" | "vmstat" | "sensors" | "ps" | "free" | "ip" | "lsblk"]
    ) || a
        .split_first()
        .is_some_and(|(cmd, args)| linux::supports(cmd, args))
}

fn log_mask(levels: &str) -> io::Result<u8> {
    let mut mask = 0;
    for level in levels.split(',') {
        let n = match level {
            "emerg" | "0" => 0,
            "alert" | "1" => 1,
            "crit" | "2" => 2,
            "err" | "error" | "3" => 3,
            "warn" | "warning" | "4" => 4,
            "notice" | "5" => 5,
            "info" | "6" => 6,
            "debug" | "7" => 7,
            _ => return Err(io::Error::other("invalid dmesg level")),
        };
        mask |= 1 << n;
    }
    Ok(mask)
}
fn wall_time(epoch: i64) -> Option<String> {
    // Linux glibc struct tm on both supported 64-bit targets.
    #[repr(C)]
    struct Tm {
        fields: [i32; 9],
        offset: std::ffi::c_long,
        zone: *const std::ffi::c_char,
    }
    unsafe extern "C" {
        fn gmtime_r(time: *const i64, out: *mut Tm) -> *mut Tm;
    }
    let mut t = Tm {
        fields: [0; 9],
        offset: 0,
        zone: std::ptr::null(),
    };
    if unsafe { gmtime_r(&epoch, &mut t) }.is_null() {
        return None;
    }
    let [s, m, h, d, mo, y, ..] = t.fields;
    Some(format!(
        "{:04}-{:02}-{d:02} {h:02}:{m:02}:{s:02} UTC",
        y.checked_add(1900)?,
        mo + 1
    ))
}
fn log_view(data: &[u8], mask: u8, boot: Option<i64>) -> String {
    let text = String::from_utf8_lossy(data);
    let mut lines = Vec::new();
    let mut bytes = 0;
    for line in text.lines().rev() {
        if line.is_empty() || line.len() > 500 || !safe_line(line) {
            continue;
        }
        let prefix = line
            .strip_prefix('<')
            .and_then(|s| s.split_once('>'))
            .and_then(|(n, rest)| Some((n.parse::<u32>().ok()? & 7, rest)));
        if mask != 255 && prefix.is_none_or(|(prio, _)| mask & (1 << prio) == 0) {
            continue;
        }
        let row = boot
            .and_then(|b| {
                let (_, rest) = prefix?;
                let (stamp, message) = rest.trim_start().strip_prefix('[')?.split_once(']')?;
                let secs = stamp.trim().split('.').next()?.parse::<u32>().ok()?;
                let date = wall_time(b.checked_add(i64::from(secs))?)?;
                Some(format!("[{date}]{message}"))
            })
            .unwrap_or_else(|| line.into());
        bytes += row.len() + 1;
        if bytes > 6200 {
            break;
        }
        lines.push(row);
    }
    lines.reverse();
    if lines.is_empty() {
        "no matching events in retained sample".into()
    } else {
        lines.join("\n")
    }
}
fn dmesg(args: &[&str]) -> io::Result<String> {
    let mut mask = None;
    let mut time = false;
    let mut iter = args.iter().copied();
    while let Some(arg) = iter.next() {
        match arg {
            "-T" if !time => time = true,
            "--level" if mask.is_none() => mask = Some(log_mask(iter.next().unwrap_or(""))?),
            v if v.starts_with("--level=") && mask.is_none() => mask = Some(log_mask(&v[8..])?),
            _ => {
                return Err(io::Error::other(
                    "use dmesg [-T] [--level err,warn] or dmesg -w [COUNT]",
                ))
            }
        }
    }
    let btime = if time {
        Some(
            read("/proc/stat")
                .lines()
                .find_map(|s| s.strip_prefix("btime ")?.parse::<i64>().ok())
                .ok_or_else(|| io::Error::other("boot time unavailable"))?,
        )
    } else {
        None
    };
    Ok(kernel_sample().map_or_else(
        || "kernel log unavailable".into(),
        |raw| log_view(&raw, mask.unwrap_or(255), btime),
    ))
}

#[test]
fn diagnostic_log_priorities_and_time() {
    let data=b"<6>[    2.000000] info\n<3>[    3.500000] failed\n<4>[4.0] warn\n<3>[5] ssid=private\n<3>[6] aa:bb:cc:dd:ee:ff";
    let mask = log_mask("err,warn").unwrap();
    assert_eq!(
        log_view(data, mask, Some(0)),
        "[1970-01-01 00:00:03 UTC] failed\n[1970-01-01 00:00:04 UTC] warn"
    );
    assert_eq!(
        log_view(data, log_mask("6").unwrap(), None),
        "<6>[    2.000000] info"
    );
    for args in [
        &["-C"][..],
        &["--level="],
        &["--level", "warn,invalid"],
        &["-T", "-T"],
    ] {
        assert!(dmesg(args).is_err())
    }
}

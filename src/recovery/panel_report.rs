// SPDX-License-Identifier: MIT
//! A fixed diagnostic slot, armed by the installed Fedora administrator.
//! No new files, no credential access and no untrusted mount or output paths.
use std::{
    fs::{self, File, OpenOptions},
    io::Read,
    os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt},
    path::Path,
};

const SIZE: usize = 32768;
const ARM: &[u8] = b"UKE-PANEL-REPORT-ONCE-v1\n";
#[cfg(target_arch = "aarch64")]
const NOFOLLOW: i32 = 0x8000;
#[cfg(not(target_arch = "aarch64"))]
const NOFOLLOW: i32 = 0x20000;

fn armed(root: &Path, owner: u32, write: bool) -> Option<(File, u64)> {
    let dev = root.symlink_metadata().ok()?.dev();
    let mut path = root.to_owned();
    // PID 1 has no competing userspace writers. Validate every component
    // again after the clean filesystem has been mounted for the report.
    for part in ["", "var", "lib", "uke-recovery"] {
        if !part.is_empty() {
            path.push(part);
        }
        let m = path.symlink_metadata().ok()?;
        if !m.is_dir()
            || m.uid() != owner
            || m.dev() != dev
            || m.mode() & 0o022 != 0
            || (part == "uke-recovery" && m.mode() & 0o7777 != 0o700)
        {
            return None;
        }
    }
    path.push("panel-failure.log");
    let check = |m: &fs::Metadata| {
        m.is_file()
            && m.dev() == dev
            && m.uid() == owner
            && m.nlink() == 1
            && m.mode() & 0o7777 == 0o600
            && m.len() == SIZE as u64
            && m.blocks() >= SIZE as u64 / 512
    };
    let before = path.symlink_metadata().ok()?;
    if !check(&before) {
        return None;
    }
    let file = OpenOptions::new()
        .read(true)
        .write(write)
        .custom_flags(NOFOLLOW)
        .open(path)
        .ok()?;
    let m = file.metadata().ok()?;
    if !check(&m) || m.ino() != before.ino() {
        return None;
    }
    let mut buf = vec![0; SIZE];
    file.read_exact_at(&mut buf, 0).ok()?;
    (buf.starts_with(ARM) && buf[ARM.len()..].iter().all(|&b| b == 0)).then_some((file, m.ino()))
}

// Check ext4 magic, clean state, journal replay, orphan file and orphan list.
// A normal journaled write must never recover a dirty volume on this path.
fn clean(sb: &[u8; 256]) -> bool {
    sb[56..60] == [0x53, 0xef, 1, 0]
        && sb[96] & 4 == 0
        && sb[102] & 1 == 0
        && sb[232..236] == [0; 4]
}

fn snippet(path: &Path, limit: u64) -> String {
    let mut data = Vec::new();
    if File::open(path)
        .and_then(|f| f.take(limit).read_to_end(&mut data))
        .is_err()
    {
        return "unavailable".into();
    }
    String::from_utf8_lossy(&data).trim().to_string()
}

fn tail(raw: &[u8]) -> String {
    let text = String::from_utf8_lossy(raw);
    let mut selected = Vec::new();
    for line in text.lines().rev() {
        if line.len() > 384 || line.chars().any(char::is_control) {
            continue;
        }
        let lower = line.to_ascii_lowercase();
        if [
            "cmdline",
            "command line",
            "serial",
            "password",
            "token",
            "key=",
            "androidboot",
            "mac address",
            "uuid",
            "imei",
            "credential",
            "secret",
            "private",
            "0x0000ffff",
        ]
        .iter()
        .any(|v| lower.contains(v))
        {
            continue;
        }
        if [
            "drm",
            "mdss",
            "msm_dpu",
            "dsi",
            "o82",
            "dispcc",
            "aux_bridge",
            "hpd",
            "ktz8866",
            "probe deferral",
            "display module failed",
        ]
        .iter()
        .any(|v| lower.contains(v))
        {
            selected.push(line);
            if selected.len() == 40 {
                break;
            }
        }
    }
    selected.reverse();
    selected.join("\n")
}

fn report() -> Vec<u8> {
    unsafe extern "C" {
        fn klogctl(action: i32, buffer: *mut u8, len: i32) -> i32;
    }
    let mut text = format!("Uke Recovery {} before first frame\nDRM\n", crate::VERSION);
    if let Ok(entries) = fs::read_dir("/sys/class/drm") {
        for entry in entries.flatten().take(32) {
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            if !name.starts_with("card") || name.len() > 64 {
                continue;
            }
            let p = entry.path();
            text.push_str(&format!(
                "{} status={} enabled={} dpms={}\n",
                name,
                snippet(&p.join("status"), 32),
                snippet(&p.join("enabled"), 32),
                snippet(&p.join("dpms"), 32)
            ));
        }
    }
    let mounted = crate::mount_fs("debugfs", "/sys/kernel/debug", "debugfs", 15, "");
    text.push_str("devices_deferred\n");
    text.push_str(&snippet(
        Path::new("/sys/kernel/debug/devices_deferred"),
        8192,
    ));
    if mounted {
        unsafe {
            crate::umount(c"/sys/kernel/debug".as_ptr());
        }
    }
    // SYSLOG_ACTION_READ_ALL reads the tail without clearing it.
    let mut data = vec![0u8; 131072];
    let got = unsafe { klogctl(3, data.as_mut_ptr(), data.len() as i32) };
    text.push_str("\ndisplay dmesg tail\n");
    if got > 0 {
        text.push_str(&tail(&data[..got as usize]));
    } else {
        text.push_str("unavailable");
    }
    text.push_str("\nend\n");
    let mut bytes = text.into_bytes();
    bytes.resize(SIZE, b' ');
    bytes
}

fn fill(root: &Path, owner: u32, inode: u64, data: &[u8]) -> bool {
    if data.len() != SIZE || data.starts_with(ARM) {
        return false;
    }
    let Some((file, seen)) = armed(root, owner, true) else {
        return false;
    };
    if seen != inode || file.write_all_at(data, 0).is_err() || file.sync_all().is_err() {
        return false;
    }
    let mut readback = vec![0; SIZE];
    file.read_exact_at(&mut readback, 0).is_ok() && readback == data
}

pub(super) fn record(dev: &str) {
    let root = Path::new(crate::ROOT);
    if std::process::id() != 1
        || !crate::repair::correct_root(dev)
        || crate::partition().as_deref() != Some(dev)
    {
        return;
    }
    let Some((file, ino)) = armed(root, 0, false) else {
        return;
    };
    drop(file);
    let Some(name) = dev.strip_prefix("/dev/") else {
        return;
    };
    if !crate::read(format!("/sys/class/block/{name}/uevent"))
        .lines()
        .any(|l| l == "PARTNAME=userdata")
        || !crate::read("/proc/self/mountinfo").lines().any(|l| {
            l.split_ascii_whitespace().nth(4) == Some(crate::ROOT)
                && l.split_once(" - ")
                    .is_some_and(|(_, v)| v.split_ascii_whitespace().take(2).eq(["ext4", dev]))
        })
        || crate::battery() < 20
        || unsafe { crate::storage(1) } < 256 * 1024 * 1024
    {
        return;
    }
    let mut sb = [0u8; 256];
    if File::open(dev)
        .and_then(|f| f.read_exact_at(&mut sb, 1024))
        .is_err()
        || !clean(&sb)
    {
        return;
    }
    let data = report();
    if unsafe { crate::umount(c"/system".as_ptr()) } != 0 {
        return;
    }
    if crate::partition().as_deref() == Some(dev) && crate::volume::mount(dev, 14) {
        if !fill(root, 0, ino, &data) {
            crate::boot_note("panel report write failed");
        }
        unsafe {
            crate::umount(c"/system".as_ptr());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{symlink, PermissionsExt};
    #[test]
    fn refuses_unclean_ext4_and_orphans() {
        let mut sb = [0u8; 256];
        sb[56..60].copy_from_slice(&[0x53, 0xef, 1, 0]);
        assert!(clean(&sb));
        for (at, mask) in [
            (56, 1),
            (57, 1),
            (58, 1),
            (58, 2),
            (96, 4),
            (102, 1),
            (232, 1),
        ] {
            sb[at] ^= mask;
            assert!(!clean(&sb));
            sb[at] ^= mask;
        }
    }
    #[test]
    fn display_tail_excludes_unrelated_and_sensitive_messages() {
        let messages = "wifi ready\nDRM: serial=123\ndsi failed\nKernel command line: drm.debug=1\nO82 probe deferred\n";
        assert_eq!(tail(messages.as_bytes()), "dsi failed\nO82 probe deferred");
        assert_eq!(tail("DRM ok\n".repeat(50).as_bytes()).lines().count(), 40);
    }
    #[test]
    fn only_consumes_a_preallocated_private_slot_once() {
        let root = std::env::temp_dir().join(format!("uke-panel-test-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let uid = root.metadata().unwrap().uid();
        let dir = root.join("var/lib/uke-recovery");
        fs::create_dir_all(&dir).unwrap();
        for p in [&root, &root.join("var"), &root.join("var/lib"), &dir] {
            fs::set_permissions(p, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let path = dir.join("panel-failure.log");
        assert!(armed(&root, uid, false).is_none());
        let mut arm = ARM.to_vec();
        arm.resize(SIZE, 0);
        fs::write(&path, &arm).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let ino = armed(&root, uid, false).unwrap().1;
        assert!(armed(&root, uid.wrapping_add(1), false).is_none());
        let link = dir.join("other");
        fs::hard_link(&path, &link).unwrap();
        assert!(armed(&root, uid, true).is_none());
        fs::remove_file(&link).unwrap();
        fs::rename(&path, &link).unwrap();
        symlink(&link, &path).unwrap();
        assert!(armed(&root, uid, true).is_none());
        fs::remove_file(&path).unwrap();
        fs::rename(&link, &path).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(armed(&root, uid, true).is_none());
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(armed(&root, uid, true).is_none());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let data = vec![b'a'; SIZE];
        assert!(!fill(&root, uid, ino + 1, &data));
        assert!(!fill(&root, uid, ino, &data[1..]));
        assert_eq!(fs::read(&path).unwrap(), arm);
        assert!(fill(&root, uid, ino, &data));
        assert!(!fill(&root, uid, ino, &data));
        assert_eq!(fs::read(&path).unwrap(), data);
        fs::remove_dir_all(&root).unwrap();
    }
}

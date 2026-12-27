// SPDX-License-Identifier: MIT
//! Fixed maintenance actions inside the authenticated, offline Fedora root.
use std::{
    collections::VecDeque,
    io::{self, Read},
    process::{Command, Stdio},
    sync::Mutex,
};

static LOG: Mutex<String> = Mutex::new(String::new());

fn args(id: u8) -> io::Result<Vec<&'static str>> {
    let mut v = vec![
        "/usr/bin/dnf5",
        "--setopt=logdir=/run/uke-recovery-dnf",
        "--setopt=log_size=32k",
        "--setopt=log_rotate=1",
    ];
    if id == 10 {
        v.extend(["--no-plugins", "--cacheonly", "--disable-repo=*", "check"]);
        return Ok(v);
    }
    v.extend([
        "--assumeyes",
        "--refresh",
        "--setopt=pkg_gpgcheck=1",
        "--setopt=*.pkg_gpgcheck=1",
        "--setopt=localpkg_gpgcheck=1",
        "--setopt=install_weak_deps=False",
        "--exclude=kernel*,senemos-*,uke-recoveryctl,uke-firmware*,grub*,shim*,dracut*,systemd-boot*,linux-firmware*",
    ]);
    match id {
        11 => v.push("upgrade"),
        12 => v.extend(["reinstall", "bash", "coreutils", "rpm", "dnf5"]),
        _ => return Err(io::ErrorKind::InvalidInput.into()),
    }
    Ok(v)
}

pub(crate) fn system(bin: &str) -> Command {
    let mut c = Command::new(bin);
    c.env_clear()
        .env("PATH", "/usr/bin:/usr/sbin")
        .env("LC_ALL", "C")
        .env("HOME", "/root")
        .env("TERM", "dumb")
        .stdin(Stdio::null());
    c
}

// Drain both streams continuously. Even a single unterminated line must not
// grow the buffer, and repository credentials must stay off the display.
pub(crate) fn tail(mut data: impl Read) -> io::Result<String> {
    let mut lines = VecDeque::with_capacity(24);
    let mut line = String::with_capacity(180);
    let mut buf = [0; 4096];
    loop {
        let n = match data.read(&mut buf) {
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            result => result?,
        };
        if n == 0 {
            buf[0] = b'\n';
        }
        for &b in &buf[..n.max(1)] {
            if matches!(b, b'\r' | b'\n') {
                if !line.is_empty() {
                    if lines.len() == 24 {
                        lines.pop_front();
                    }
                    let lower = line.to_ascii_lowercase();
                    if [
                        "://", "@", "token", "password", "authorization", "secret", "passphrase",
                        "passwd", "credential", "psk", "api_key", "private key", "cookie",
                    ]
                        .iter()
                        .any(|s| lower.contains(s))
                    {
                        lines.push_back("[redacted]".to_owned());
                    } else {
                        lines.push_back(line.clone());
                    }
                    line.clear();
                }
            } else if line.len() < 180 && b == b'\t' {
                line.push(' ');
            } else if line.len() < 180 && (b' '..=b'~').contains(&b) {
                line.push(char::from(b));
            }
        }
        if n == 0 {
            break;
        }
    }
    Ok(lines.make_contiguous().join("\n"))
}

pub fn logs() -> io::Result<String> {
    Ok(LOG.lock().map_err(|_| io::ErrorKind::Other)?.clone())
}

fn enough(row: &str) -> bool {
    let mut fields = row.split_ascii_whitespace();
    let fs = fields.next();
    let bytes = fields.next().and_then(|n| n.parse::<u64>().ok());
    let inodes = fields.next().and_then(|n| n.parse::<u64>().ok());
    // Btrfs allocates inodes dynamically and reports zero free.
    bytes.is_some_and(|n| n >= 8 << 30)
        && (inodes.is_some_and(|n| n >= 65536) || (fs == Some("btrfs") && inodes == Some(0)))
}

pub(crate) fn resources() -> io::Result<()> {
    if crate::battery() < 40
        || crate::read("/sys/class/power_supply/qcom-battmgr-bat/health") != "Good"
    {
        return Err(io::ErrorKind::StorageFull.into());
    }
    let space = system("/usr/bin/df")
        .args([
            "-B1",
            "--output=fstype,avail,iavail",
            "/",
            "/var",
            "/var/cache",
        ])
        .output()?;
    if !space.status.success()
        || String::from_utf8_lossy(&space.stdout)
            .lines()
            .skip(1)
            .filter(|row| enough(row))
            .count()
            != 3
    {
        return Err(io::ErrorKind::StorageFull.into());
    }
    Ok(())
}

pub fn launch(id: u8) -> io::Result<String> {
    let cmd = args(id)?;
    let mut log = LOG.try_lock().map_err(|_| io::ErrorKind::WouldBlock)?;
    if id != 10 {
        resources()?;
    }
    use std::os::unix::fs::DirBuilderExt;
    std::fs::DirBuilder::new()
        .mode(0o700)
        .recursive(true)
        .create("/run/uke-recovery-dnf")?;
    let (reader, writer) = io::pipe()?;
    use std::os::unix::process::CommandExt;
    let mut command=system(cmd[0]);
    // Apply a lower CPU priority to the DNF child, never the display or network.
    unsafe { command.pre_exec(||{
        unsafe extern "C" { fn nice(incr:i32)->i32; }
        nice(8); Ok(())
    }); }
    let mut child = command
        .args(&cmd[1..])
        .stdout(writer.try_clone()?)
        .stderr(writer)
        .spawn()?;
    // Command owns the redirected descriptors. Close both parent copies before draining.
    drop(command);
    // Wait even if reading the diagnostic stream failed. No timeout or UI
    // cancellation may terminate an RPM transaction partway through.
    let output = tail(reader);
    let status = child.wait()?;
    *log = output?;
    Ok(format!(
        "{}\n{}",
        if status.success() { "OK" } else { "FAIL" },
        *log
    ))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fixed_dnf_jobs() {
        for id in 0..=255 {
            let v = args(id);
            assert_eq!(v.is_ok(), (10..=12).contains(&id));
            if let Ok(v) = v {
                assert_eq!(v[0], "/usr/bin/dnf5");
                if id == 10 {
                    assert!(v.contains(&"--disable-repo=*"));
                    assert!(v.contains(&"--cacheonly"));
                } else {
                    assert!(v.contains(&"--setopt=*.pkg_gpgcheck=1"));
                    assert!(v.contains(&"--setopt=pkg_gpgcheck=1"));
                    assert!(v.contains(&"--setopt=localpkg_gpgcheck=1"));
                }
                assert!(!v
                    .iter()
                    .any(|s| s.contains("nogpg") || s.contains("allowerasing")));
                if id != 10 {
                    assert!(v
                        .iter()
                        .any(|s| s.contains("kernel*") && s.contains("uke-recoveryctl")));
                }
            }
        }
        assert!(args(11).unwrap().contains(&"upgrade"));
        assert!(args(12)
            .unwrap()
            .ends_with(&["reinstall", "bash", "coreutils", "rpm", "dnf5"]));
    }
    #[test]
    fn bounded_tail_redacts_urls_and_terminal_controls() {
        assert_eq!(tail(&b"1024\t/usr\n"[..]).unwrap(), "1024 /usr");
        let mut fixture = (0..40).map(|n| format!("step {n}\n")).collect::<String>();
        fixture.push_str("Download failed https://user:secret@example.invalid/p/?token=secret\n");
        fixture.push_str(&"x".repeat(256 * 1024));
        fixture.push_str("\n\x1b[32mDONE\t!\r\n");
        let result = tail(fixture.as_bytes()).unwrap();
        assert_eq!(result.lines().count(), 24);
        assert!(result.starts_with("step 19\n"));
        assert!(!result.contains("secret"));
        assert!(result
            .lines()
            .all(|line| line.len() <= 180 && line.chars().all(|c| !c.is_control())));
        assert!(result.contains("DONE"));
    }
    #[test]
    fn budget_requires_blocks_and_fixed_inodes() {
        assert!(enough("ext4 8589934592 65536"));
        assert!(!enough("ext4 8589934591 65536"));
        assert!(!enough("ext4 8589934592 65535"));
        assert!(!enough("ext4 8589934592 0"));
        assert!(enough("btrfs 8589934592 0"));
        assert!(!enough("btrfs 8589934591 0"));
        assert!(!enough("btrfs 8589934592 -"));
    }
}

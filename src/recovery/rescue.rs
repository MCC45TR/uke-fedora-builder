// SPDX-License-Identifier: MIT
//! Fixed operations for the authenticated Fedora worker. No user strings
//! cross the worker boundary, including paths, passphrases and unit names.
use crate::maintenance::{self, system, tail};
use std::{
    fs::{self, File},
    io::{self, Read, Write},
    os::unix::fs::{symlink, MetadataExt, OpenOptionsExt},
    path::Path,
    process::{Command, Stdio},
};
pub const HELP: &str = "ukerec journal last|errors|failed|kernel|boot -1|priority error
ukerec systemctl failed|status|list-units | dnf history|check | rpm history|broken|verify|list
ukerec repair rpmdb|selinux|fstab|desktop --dry-run|CONFIRM
ukerec repair systemd|network|packages|initramfs|bootloader --dry-run
ukerec repair permissions --dry-run|CONFIRM
ukerec disk usage|check | disk cleanup --dry-run | luks status|unlock
Use files on for offline Fedora. Unlock only on the tablet. Repairs require a local confirmation.";
fn deny() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}
fn ensure(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(deny())
    }
}
fn invalid() -> io::Error {
    io::ErrorKind::InvalidInput.into()
}
pub fn op(args: &[&str], confirmed: bool) -> io::Result<u8> {
    match args {
        ["journal", "last"] => Ok(80),
        ["journal", "errors"] | ["journal", "priority", "error"] => Ok(81),
        ["journal" | "systemctl", "failed"] => Ok(82),
        ["rpm" | "dnf", "history"] => Ok(83),
        ["rpm", "broken"] | ["dnf", "check"] => Ok(84),
        ["systemctl", "status"] => Ok(96),
        ["systemctl", "list-units"] => Ok(97),
        ["journal", "boot", "-1"] => Ok(98),
        ["journal", "kernel"] => Ok(99),
        ["rpm", "verify"] => Ok(100),
        ["rpm", "list"] => Ok(101),
        ["repair", "systemd", "--dry-run"] => Ok(102),
        ["repair", "network", "--dry-run"] => Ok(103),
        ["repair", "permissions", "--dry-run"] => Ok(104),
        ["repair", "packages", "--dry-run"] => Ok(105),
        ["repair", "initramfs", "--dry-run"] => Ok(106),
        ["repair", "bootloader", "--dry-run"] => Ok(107),
        ["repair", "permissions", "CONFIRM"] if confirmed => Ok(108),
        ["repair", "permissions", "CONFIRM"] => Err(deny()),
        ["disk", "usage"] => Ok(85),
        ["disk", "cleanup", "--dry-run"] => Ok(86),
        ["disk", "check"] => Ok(87),
        ["repair", name, mode] => {
            let id = match *name {
                "rpmdb" => 88,
                "selinux" => 89,
                "fstab" => 90,
                "desktop" => 91,
                _ => return Err(invalid()),
            };
            match *mode {
                "--dry-run" => Ok(id),
                "CONFIRM" if confirmed => Ok(id + 4),
                "CONFIRM" => Err(deny()),
                _ => Err(invalid()),
            }
        }
        _ => Err(invalid()),
    }
}
pub fn run(b: &mut crate::Backend, args: &[&str], _confirmed: bool) -> io::Result<String> {
    match args {
        ["luks", "status"] => Ok(if b.encrypted.is_some() {
            "LUKS2 locked"
        } else if b.device.as_deref() == Some(crate::encrypted::mapping().as_str()) {
            "LUKS2 unlocked (read-only)"
        } else if b.device.is_some() {
            "Fedora root is not a LUKS mapping"
        } else {
            "No recognized Fedora root"
        }
        .into()),
        ["luks", "unlock"] => {
            if b.encrypted.is_none() {
                return run(b, &["luks", "status"], false);
            }
            ensure(
                !b.layout_frozen
                    && !b.sharing
                    && !b.network_active
                    && !b.guest_active
                    && !b.provision_media
                    && b.detached.is_none()
                    && b.fs_job.is_none()
                    && crate::repair::local_allowed(),
            )?;
            Ok("LOCAL_LUKS_UNLOCK".into())
        }
        _ => Err(invalid()),
    }
}

// All ancestors are real directories controlled by root. An alternate
// symlink or writable parent must never redirect a repair or lookup.
fn directory(p: &Path) -> io::Result<()> {
    ensure(p.is_absolute())?;
    for d in p.ancestors() {
        let m = d.symlink_metadata()?;
        ensure(m.is_dir() && m.uid() == 0 && m.mode() & 0o022 == 0)?;
    }
    Ok(())
}
fn regular(p: &Path) -> io::Result<fs::Metadata> {
    directory(p.parent().ok_or_else(invalid)?)?;
    let m = p.symlink_metadata()?;
    ensure(m.is_file() && m.uid() == 0 && m.mode() & 0o022 == 0)?;
    Ok(m)
}
fn text(p: &str) -> io::Result<String> {
    ensure(regular(Path::new(p))?.len() <= 65536)?;
    let mut data = String::new();
    File::open(p)?.take(65537).read_to_string(&mut data)?;
    ensure(data.len() <= 65536 && !data.contains('\0'))?;
    Ok(data)
}
fn absent(p: &str) -> io::Result<bool> {
    match fs::symlink_metadata(p) {
        Ok(_) => Ok(false),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(true),
        Err(e) => Err(e),
    }
}
fn tool(bin: &str) -> io::Result<Command> {
    ensure(regular(Path::new(bin))?.mode() & 0o111 != 0)?;
    let mut cmd = system(bin);
    cmd.stderr(Stdio::null());
    Ok(cmd)
}
fn collect(cmd: &mut Command) -> io::Result<(bool, String)> {
    let mut child = cmd.stdout(Stdio::piped()).spawn()?;
    let out = tail(child.stdout.take().ok_or_else(invalid)?);
    let status = child.wait()?;
    Ok((status.success(), out?))
}
fn journal(id: u8) -> io::Result<String> {
    let machine = text("/etc/machine-id")?;
    let machine = machine.trim();
    ensure(machine.len() == 32 && machine.bytes().all(|c| c.is_ascii_hexdigit()))?;
    let log = format!("/var/log/journal/{machine}");
    directory(Path::new(&log))?;
    let mut cmd = tool("/usr/bin/journalctl")?;
    cmd.args([
        "--directory",
        &log,
        if id == 98 { "--boot=-1" } else { "--boot=0" },
        "--no-pager",
        "--quiet",
        "--lines=24",
        "--output=short-iso",
        "--no-hostname",
    ]);
    match id {
        99 => {
            cmd.arg("_TRANSPORT=kernel");
        }
        81 => {
            cmd.arg("--priority=err");
        }
        82 => {
            cmd.args([
                "MESSAGE_ID=be02cf6855d2428ba40df7e9d022f03d",
                "MESSAGE_ID=d9b373ed55a64feb8242e02dbe79a49c",
                "_PID=1",
            ]);
        }
        _ => {}
    }
    let (ok, s) = collect(&mut cmd)?;
    Ok(if !s.is_empty() && ok {
        s
    } else if ok {
        "No matching records in the selected stored boot".into()
    } else {
        return Err(io::Error::other("journal unavailable"));
    })
}
fn history() -> io::Result<String> {
    // Never display DNF command lines. They may include repo credentials.
    let mut jq = tool("/usr/bin/jq")?;
    jq.args(["-r",r#"sort_by(.id) | .[-24:][] | [.id, (.start_time|todateiso8601), .status, .altered_count, (.actions|join(","))] | map(tostring) | join(" ")"#]);
    let mut dnf = tool("/usr/bin/dnf5")?
        .args([
            "--no-plugins",
            "--cacheonly",
            "--disable-repo=*",
            "--setopt=logdir=/run",
            "history",
            "list",
            "--json",
        ])
        .stdout(Stdio::piped())
        .spawn()?;
    let out = collect(jq.stdin(dnf.stdout.take().ok_or_else(invalid)?));
    drop(jq);
    ensure(dnf.wait()?.success())?;
    let (ok, s) = out?;
    ensure(ok)?;
    Ok(format!("ID UTC Status Packages Actions\n{s}"))
}
fn usage(cleanup: bool) -> io::Result<String> {
    let roots: &[&str] = if cleanup {
        &["/var/cache/libdnf5", "/var/cache/dnf"]
    } else {
        &["/usr", "/home", "/var", "/root", "/opt", "/srv", "/etc"]
    };
    let mut rows = Vec::new();
    for &p in roots {
        if absent(p)? {
            continue;
        }
        directory(Path::new(p))?;
        let (ok, s) = collect(tool("/usr/bin/du")?.args(["-sx", "-B1", "--", p]))?;
        ensure(ok)?;
        rows.push((
            s.split_ascii_whitespace()
                .next()
                .and_then(|n| n.parse::<u64>().ok())
                .ok_or_else(invalid)?,
            p,
        ));
    }
    rows.sort_unstable_by(|a, b| b.cmp(a));
    let mut result = if cleanup {
        "Dry run. DNF cache upper bounds in bytes (includes metadata). Nothing deleted.".to_owned()
    } else {
        let (ok, s) =
            collect(tool("/usr/bin/df")?.args(["-B1", "--output=size,used,avail,iavail", "/"]))?;
        ensure(ok)?;
        format!("{s}\nLargest standard directories in bytes")
    };
    for (size, name) in rows {
        result.push_str(&format!("\n{size} {name}"))
    }
    Ok(result)
}
fn root_info(table: &str) -> io::Result<(&str, &str)> {
    let mut roots = table
        .lines()
        .filter(|s| s.split_ascii_whitespace().nth(4) == Some("/"));
    let line = roots.next().ok_or_else(invalid)?;
    ensure(roots.next().is_none())?;
    let flags = line.split_ascii_whitespace().nth(5).ok_or_else(invalid)?;
    ensure(
        ["rw", "nodev", "nosuid"]
            .iter()
            .all(|f| flags.split(',').any(|s| s == *f)),
    )?;
    let mut item = line
        .split_once(" - ")
        .ok_or_else(invalid)?
        .1
        .split_ascii_whitespace();
    let kind = item.next().ok_or_else(invalid)?;
    let dev = item
        .next()
        .and_then(|d| d.strip_prefix("/dev/"))
        .ok_or_else(invalid)?;
    ensure(
        matches!(kind, "ext4" | "btrfs")
            && dev.starts_with("sd")
            && dev.bytes().all(|c| c.is_ascii_alphanumeric()),
    )?;
    Ok((kind, dev))
}
fn check(kind: &str, dev: &str) -> io::Result<String> {
    let stats = if kind == "ext4" {
        format!(
            "errors_count {}",
            fs::read_to_string(format!("/sys/fs/ext4/{dev}/errors_count"))?.trim()
        )
    } else {
        let mut found = None;
        for dir in fs::read_dir("/sys/fs/btrfs")? {
            let d = dir?.path();
            if !d.is_dir() || !d.join("devices").join(dev).try_exists()? {
                continue;
            }
            ensure(found.is_none())?;
            let mut members = fs::read_dir(d.join("devinfo"))?;
            let member = members.next().ok_or_else(invalid)??;
            ensure(members.next().is_none())?;
            found = Some(fs::read_to_string(member.path().join("error_stats"))?);
        }
        found.ok_or_else(invalid)?
    };
    let mut errors = false;
    ensure(!stats.is_empty())?;
    for row in stats.lines() {
        let n = row
            .split_ascii_whitespace()
            .nth(1)
            .and_then(|v| v.parse::<u64>().ok())
            .ok_or_else(invalid)?;
        errors |= n != 0;
    }
    Ok(format!("{} {kind} kernel counters (read only)\n{}\nFor full offline ext4 checks use Disk in Recovery.",if errors{"WARN"}else{"OK"},stats.trim()))
}

// In Recovery the installed SELinux policy is not running. Carry any
// existing on-disk label over to new inodes before publishing them.
fn retain_label(old: &Path, new: &Path) -> io::Result<()> {
    use std::ffi::c_char;
    use std::os::fd::AsRawFd;
    unsafe extern "C" {
        fn fgetxattr(fd: i32, name: *const c_char, value: *mut u8, size: usize) -> isize;
        fn fsetxattr(
            fd: i32,
            name: *const c_char,
            value: *const u8,
            size: usize,
            flags: i32,
        ) -> i32;
    }
    let original = File::open(old)?;
    let mut label = [0u8; 4096];
    let name = c"security.selinux".as_ptr();
    let n = unsafe { fgetxattr(original.as_raw_fd(), name, label.as_mut_ptr(), label.len()) };
    if n < 0 {
        let e = io::Error::last_os_error();
        if e.raw_os_error() == Some(61) {
            return Ok(());
        } // ENODATA
        return Err(e);
    }
    let dest = File::open(new)?;
    let mut current = [0u8; 4096];
    let size = unsafe { fgetxattr(dest.as_raw_fd(), name, current.as_mut_ptr(), current.len()) };
    if (n != size || label != current)
        && unsafe { fsetxattr(dest.as_raw_fd(), name, label.as_ptr(), n as usize, 0) } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}
fn fstab_plan(old: &str, label: &str, kind: &str) -> io::Result<String> {
    ensure(matches!(label, "linux" | "userdata") && matches!(kind, "ext4" | "btrfs"))?;
    let mut found = false;
    let mut new = String::new();
    for line in old.split_inclusive('\n') {
        let row = line.trim();
        if row.is_empty() || row.starts_with('#') {
            new.push_str(line);
            continue;
        }
        let cols: Vec<_> = row
            .split_ascii_whitespace()
            .take_while(|s| !s.starts_with('#'))
            .collect();
        ensure((4..=6).contains(&cols.len()))?;
        if cols[1] != "/" {
            ensure(
                !matches!(cols[0], "PARTLABEL=userdata" | "PARTLABEL=linux")
                    && !cols[1].starts_with("//"),
            )?;
            new.push_str(line);
            continue;
        }
        ensure(
            !found
                && matches!(cols[0], "PARTLABEL=userdata" | "PARTLABEL=linux")
                && matches!(cols[2], "ext4" | "btrfs")
                && matches!(
                    cols[3],
                    "defaults,noatime"
                        | "defaults,noatime,x-systemd.growfs"
                        | "defaults,noatime,errors=remount-ro"
                )
                && cols[4..].iter().all(|s| matches!(*s, "0" | "1")),
        )?;
        found = true;
        if cols[0] == format!("PARTLABEL={label}") && cols[2] == kind {
            new.push_str(line)
        } else {
            let opts = if label == "userdata" && kind == "ext4" {
                ",x-systemd.growfs"
            } else {
                ""
            };
            new.push_str(&format!(
                "PARTLABEL={label} / {kind} defaults,noatime{opts} 0 0\n"
            ));
        }
    }
    ensure(found)?;
    Ok(new)
}
fn fstab(apply: bool, kind: &str, dev: &str) -> io::Result<String> {
    const FILE: &str = "/etc/fstab";
    const TEMP: &str = "/etc/.uke-fstab.new";
    const BACKUP: &str = "/etc/fstab.uke-before";
    let info = fs::read_to_string(format!("/sys/class/block/{dev}/uevent"))?;
    let label = info
        .lines()
        .find_map(|l| l.strip_prefix("PARTNAME="))
        .ok_or_else(invalid)?;
    let old = text(FILE)?;
    let new = fstab_plan(&old, label, kind)?;
    if new == old {
        return Ok("Root entry already matches this installation".into());
    }
    ensure(regular(Path::new(FILE))?.nlink() == 1 && absent(TEMP)? && absent(BACKUP)?)?;
    if apply {
        // Preserve labels and access controls on the replacement inode.
        let f = File::options()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(TEMP)?;
        let result = (|| -> io::Result<()> {
            (&f).write_all(new.as_bytes())?;
            ensure(
                tool("/usr/bin/cp")?
                    .args([
                        "--attributes-only",
                        "--preserve=mode,ownership,xattr",
                        "--",
                        FILE,
                        TEMP,
                    ])
                    .stdout(Stdio::null())
                    .status()?
                    .success(),
            )?;
            retain_label(Path::new(FILE), Path::new(TEMP))?;
            f.sync_all()?;
            ensure(text(TEMP)? == new && text(FILE)? == old)?;
            fs::hard_link(FILE, BACKUP)?;
            File::open("/etc")?.sync_all()?;
            fs::rename(TEMP, FILE)?;
            File::open("/etc")?.sync_all()
        })();
        if result.is_err() {
            let _ = fs::remove_file(TEMP);
        }
        result?;
    }
    Ok(format!(
        "{} root entry PARTLABEL={label} / {kind}. Backup {BACKUP}",
        if apply { "Updated" } else { "Would restore" }
    ))
}
fn selinux(apply: bool) -> io::Result<String> {
    let cfg = text("/etc/selinux/config")?;
    ensure(
        cfg.lines()
            .map(str::trim)
            .filter(|l| l.starts_with("SELINUX="))
            .eq(["SELINUX=enforcing"]),
    )?;
    const MARKER: &str = "/.autorelabel";
    if !absent(MARKER)? {
        ensure(matches!(text(MARKER)?.trim(), "" | "-F"))?;
        return Ok("SELinux relabel already requested".into());
    }
    if apply {
        File::options()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(MARKER)?
            .sync_all()?;
        File::open("/")?.sync_all()?;
        Ok("SELinux relabel requested for next Fedora boot".into())
    } else {
        Ok("Would create /.autorelabel for next Fedora boot. Enforcing stays enabled.".into())
    }
}
fn desktop(apply: bool) -> io::Result<String> {
    let units = Path::new("/usr/lib/systemd/system");
    let target = Path::new("/etc/systemd/system");
    directory(units)?;
    directory(target)?;
    let mut candidates = Vec::new();
    for unit in [
        "gdm.service",
        "plasmalogin.service",
        "sddm.service",
        "lightdm.service",
    ] {
        let path = units.join(unit);
        if !absent(path.to_str().ok_or_else(invalid)?)? {
            regular(&path)?;
            candidates.push(unit);
        }
    }
    ensure(candidates.len() == 1)?;
    let mut changes = Vec::new();
    for (name, unit) in [
        ("display-manager.service", candidates[0]),
        ("default.target", "graphical.target"),
    ] {
        let dest = target.join(name);
        let source = units.join(unit);
        regular(&source)?;
        if absent(dest.to_str().ok_or_else(invalid)?)? {
            changes.push((dest, source))
        } else {
            // Never unmask a service or override a custom target.
            ensure(
                dest.symlink_metadata()?.file_type().is_symlink() && dest.canonicalize()? == source,
            )?;
        }
    }
    if changes.is_empty() {
        return Ok("Graphical target and display manager already configured".into());
    }
    let mut result = String::new();
    for (dest, source) in changes {
        if apply {
            symlink(&source, &dest)?;
            File::open(target)?.sync_all()?;
        }
        result.push_str(&format!(
            "{} {} -> {}\n",
            if apply { "Created" } else { "Would create" },
            dest.display(),
            source.display()
        ));
    }
    Ok(result)
}
fn inventory(db: &str) -> io::Result<Vec<String>> {
    let mut cmd = tool("/usr/bin/rpm")?;
    cmd.args(["--noplugins", "--dbpath", db, "-qa", "--qf", "%{NEVRA}\\n"]);
    let mut child = cmd.stdout(Stdio::piped()).spawn()?;
    let mut out = String::new();
    let read = child
        .stdout
        .take()
        .ok_or_else(invalid)?
        .take(4 * 1024 * 1024)
        .read_to_string(&mut out);
    ensure(
        child.wait()?.success() && read? > 0 && out.len() < 4 * 1024 * 1024 && out.ends_with('\n'),
    )?;
    let mut rows: Vec<_> = out.lines().map(str::to_owned).collect();
    rows.sort_unstable();
    Ok(rows)
}
fn rpmdb(apply: bool) -> io::Result<String> {
    const DB: &str = "/usr/lib/sysimage/rpm";
    const COPY: &str = "/usr/lib/sysimage/rpm.uke-before";
    let dir = Path::new(DB);
    directory(dir)?;
    let m = regular(&dir.join("rpmdb.sqlite"))?;
    ensure((4096..=1 << 30).contains(&m.len()) && absent(COPY)?)?;
    for entry in fs::read_dir(dir)? {
        let p = entry?.path();
        let item = regular(&p)?;
        let name = p.file_name().and_then(|s| s.to_str()).ok_or_else(invalid)?;
        ensure(
            item.nlink() == 1
                && match name {
                    "rpmdb.sqlite" => true,
                    "rpmdb.sqlite-shm" => item.len() <= 16 << 20,
                    ".rpm.lock" | ".keyring.lock" | "rpmdb.sqlite-wal" => item.len() == 0,
                    _ => false,
                },
        )?;
    }
    if !apply {
        return Ok(format!("Would rebuild a copy of the {} byte RPM database, verify package inventory and keep the original in {COPY}",m.len()));
    }
    // Build against a private sibling. Until the final exchange the active
    // database is untouched, including on a failed rebuild or power loss.
    ensure(
        tool("/usr/bin/cp")?
            .args(["-a", "--", DB, COPY])
            .stdout(Stdio::null())
            .status()?
            .success(),
    )?;
    let before = inventory(COPY)?;
    for action in ["--rebuilddb", "--verifydb"] {
        ensure(
            tool("/usr/bin/rpmdb")?
                .args(["--noplugins", "--dbpath", COPY, action])
                .stdout(Stdio::null())
                .status()?
                .success(),
        )?;
    }
    ensure(inventory(COPY)? == before)?;
    let parent = File::open("/usr/lib/sysimage")?;
    retain_label(dir, Path::new(COPY))?;
    regular(&Path::new(COPY).join("rpmdb.sqlite"))?;
    for entry in fs::read_dir(COPY)? {
        let path = entry?.path();
        regular(&path)?;
        let original = dir.join(path.file_name().ok_or_else(invalid)?);
        if original.try_exists()? {
            retain_label(&original, &path)?;
        }
        File::open(path)?.sync_all()?;
    }
    File::open(COPY)?.sync_all()?;
    parent.sync_all()?;
    unsafe extern "C" {
        fn renameat2(a: i32, p: *const i8, b: i32, q: *const i8, flags: u32) -> i32;
    }
    // RENAME_EXCHANGE has no two-rename window with a missing rpmdb.
    let (old, new) = (std::ffi::CString::new(DB)?, std::ffi::CString::new(COPY)?);
    if unsafe { renameat2(-100, old.as_ptr().cast(), -100, new.as_ptr().cast(), 2) } != 0 {
        return Err(io::Error::last_os_error());
    }
    parent.sync_all()?;
    Ok(format!(
        "RPM database rebuilt and verified ({} packages). Original retained in {COPY}",
        before.len()
    ))
}
// Read installed configuration from disk. The isolated worker has no running
// Fedora system manager. Never direct systemctl to Recovery's private bus.
fn units(id: u8) -> io::Result<String> {
    let mut cmd = tool("/usr/bin/systemctl")?;
    cmd.args(["--root=/", "--no-pager", "--plain", "--no-legend"]);
    let label = match id {
        96 => {
            cmd.arg("get-default");
            "Offline default boot target"
        }
        97 => {
            cmd.args(["list-unit-files", "--type=service"]);
            "Installed service files, last 24 rows. Runtime state unavailable offline"
        }
        102 => {
            cmd.args(["list-unit-files", "--state=bad,masked,masked-runtime"]);
            "Review invalid or masked units, last 24 rows. Preserve intentional masks"
        }
        103 => {
            cmd.args([
                "list-unit-files",
                "NetworkManager.service",
                "wpa_supplicant.service",
                "systemd-resolved.service",
                "iwd.service",
            ]);
            "Offline network service configuration. No profiles or links changed"
        }
        _ => return Err(invalid()),
    };
    let (ok, rows) = collect(&mut cmd)?;
    ensure(ok)?;
    let rows = if rows.is_empty() {
        "No matching entries"
    } else {
        &rows
    };
    Ok(format!("{label}\n{rows}"))
}

fn rpm_report(id: u8) -> io::Result<String> {
    // Allow a time limit only for the read-only query and verifier. Never
    // interrupt an RPM transaction. Disable package verification scriptlets.
    tool("/usr/bin/rpm")?;
    let mut cmd = tool("/usr/bin/timeout")?;
    cmd.args(["--kill-after=3s", "90s", "/usr/bin/rpm", "--noplugins"]);
    let label = match id {
        100 => {
            cmd.args(["--verify", "--all", "--noscript", "--nodeps"]);
            "Installed file verification"
        }
        101 => {
            cmd.args(["--query", "--all", "--queryformat", "%{NEVRA}\\n"]);
            "Installed packages"
        }
        _ => return Err(invalid()),
    };
    let mut child = cmd.stdout(Stdio::piped()).spawn()?;
    let rows = tail(child.stdout.take().ok_or_else(invalid)?);
    let status = child.wait()?;
    let summary = match status.code() {
        Some(0) => "completed",
        Some(124 | 137) => "incomplete after time limit",
        _ if id == 100 => "differences found or verification failed",
        _ => return Err(io::Error::other("RPM inventory failed")),
    };
    Ok(format!(
        "{label} {summary}. Last 24 output lines\n{}",
        rows?
    ))
}

fn keyfile_mode(mode: u32) -> io::Result<bool> {
    // Only remove read access. A previously writable or executable profile
    // needs manual review before NetworkManager may be allowed to load it.
    match mode & 0o7777 {
        0o600 | 0o400 => Ok(false),
        0o640 | 0o604 | 0o644 => Ok(true),
        _ => Err(deny()),
    }
}
fn permissions(apply: bool) -> io::Result<String> {
    use std::os::unix::fs::PermissionsExt;
    let dir = Path::new("/etc/NetworkManager/system-connections");
    directory(dir)?;
    let mut files = Vec::new();
    for (index, item) in fs::read_dir(dir)?.enumerate() {
        ensure(index < 256)?;
        let path = item?.path();
        if path.extension().is_none_or(|s| s != "nmconnection") {
            continue;
        }
        let meta = regular(&path)?;
        ensure(meta.nlink() == 1 && meta.dev() == dir.metadata()?.dev())?;
        if !keyfile_mode(meta.mode())? {
            continue;
        }
        let file = File::open(&path)?;
        let current = file.metadata()?;
        ensure(
            current.ino() == meta.ino()
                && current.dev() == meta.dev()
                && current.mode() == meta.mode(),
        )?;
        files.push((file, meta));
    }
    if apply {
        // The user can turn the radio back on after starting an offline
        // session. Recheck live NetworkManager policy before any change.
        let (ok, state) = collect(tool("/usr/bin/nmcli")?.args(["-w", "3", "-t", "networking"]))?;
        ensure(ok && state.trim() == "disabled")?;
        for (file, meta) in &files {
            let current = file.metadata()?;
            ensure(
                current.uid() == 0
                    && current.nlink() == 1
                    && current.mode() == meta.mode()
                    && current.ctime() == meta.ctime()
                    && current.ctime_nsec() == meta.ctime_nsec(),
            )?;
            file.set_permissions(fs::Permissions::from_mode(0o600))?;
            file.sync_all()?;
            ensure(file.metadata()?.mode() & 0o7777 == 0o600)?;
        }
    }
    Ok(format!(
        "{} {} root-owned NetworkManager profiles to 0600. Contents unchanged",
        if apply {
            "Restricted"
        } else {
            "Would restrict"
        },
        files.len()
    ))
}

fn initramfs_plan() -> io::Result<String> {
    let release = crate::read("/proc/sys/kernel/osrelease");
    ensure(
        !release.is_empty()
            && release.len() <= 128
            && release.starts_with(|c: char| c.is_ascii_digit())
            && release
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b".+-_".contains(&c)),
    )?;
    let path = Path::new("/usr/lib/modules").join(&release);
    let mut report = format!("Running kernel {release}");
    for file in ["vmlinuz", "modules.dep", "modules.alias", "modules.builtin"] {
        let p = path.join(file);
        let size = if absent(p.to_str().ok_or_else(invalid)?)? {
            "missing".to_owned()
        } else {
            format!("{} bytes", regular(&p)?.len())
        };
        report.push_str(&format!("\n{file} {size}"));
    }
    report.push_str("\nVerify the signed kernel and matching Recovery pair in Fedora. Embedded initramfs remains unchanged.");
    Ok(report)
}

fn bootloader_plan() -> io::Result<String> {
    let slot = match crate::observed(
        &crate::read("/proc/cmdline"),
        &crate::read("/proc/bootconfig"),
    ) {
        1 => "A",
        2 => "B",
        _ => "unknown",
    };
    let mut labels = [
        ("boot_a", 0),
        ("boot_b", 0),
        ("recovery_a", 0),
        ("recovery_b", 0),
    ];
    let ufs = Path::new("/sys/devices/platform/soc/1d84000.ufshc");
    for (i, item) in fs::read_dir("/sys/class/block")?.enumerate() {
        ensure(i < 1024)?;
        let path = item?.path().canonicalize()?;
        if !path.starts_with(ufs) || !path.join("partition").is_file() {
            continue;
        }
        let event = fs::read_to_string(path.join("uevent"))?;
        for (name, count) in &mut labels {
            if event
                .lines()
                .any(|s| s.strip_prefix("PARTNAME=") == Some(*name))
            {
                *count += 1;
            }
        }
    }
    let mut report = format!("Boot slot hint {slot}. Internal partition label counts");
    for (name, count) in labels {
        report.push_str(&format!("\n{name} {count}"));
    }
    report.push_str("\nVerify both slots and rollback in Fedora. Bootloader, boot images and active slot remain unchanged.");
    Ok(report)
}

pub fn worker(id: u8) -> io::Result<String> {
    ensure((80..=108).contains(&id) && std::process::id() == 1)?;
    let table = fs::read_to_string("/proc/self/mountinfo")?;
    let (kind, dev) = root_info(&table)?;
    let info = fs::read_to_string(format!("/sys/class/block/{dev}/uevent"))?;
    ensure(
        info.lines()
            .any(|s| matches!(s, "PARTNAME=linux" | "PARTNAME=userdata")),
    )?;
    let apply = matches!(id, 92..=95 | 108);
    if apply {
        ensure(
            absent("/system-update")?
                && absent("/etc/system-update")?
                && absent("/system-update-next-boot")?
                && absent("/var/lib/uke-recovery/request")?,
        )?;
        tool("/usr/bin/df")?;
        maintenance::resources()?;
    }
    match id {
        80..=82 | 98 | 99 => journal(id),
        83 => history(),
        84 => {
            tool("/usr/bin/dnf5")?;
            maintenance::launch(10)
        }
        85 | 86 => usage(id == 86),
        87 => check(kind, dev),
        88 | 92 => rpmdb(apply),
        89 | 93 => selinux(apply),
        90 | 94 => fstab(apply, kind, dev),
        91 | 95 => desktop(apply),
        96 | 97 | 102 | 103 => units(id),
        100 | 101 => rpm_report(id),
        104 | 108 => permissions(apply),
        105 => {
            tool("/usr/bin/dnf5")?;
            let check = maintenance::launch(10)?;
            Ok(format!("Offline dependency check. No packages changed. Review any failures in Fedora before a signed DNF transaction.\n{check}"))
        }
        106 => initramfs_plan(),
        107 => bootloader_plan(),
        _ => Err(invalid()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rescue_reports_are_fixed_commands() {
        for (cmd, expected) in [
            ("systemctl failed", 82),
            ("systemctl status", 96),
            ("systemctl list-units", 97),
            ("journal boot -1", 98),
            ("journal kernel", 99),
            ("journal priority error", 81),
            ("dnf history", 83),
            ("dnf check", 84),
            ("rpm verify", 100),
            ("rpm list", 101),
            ("repair systemd --dry-run", 102),
            ("repair network --dry-run", 103),
            ("repair permissions --dry-run", 104),
            ("repair packages --dry-run", 105),
            ("repair initramfs --dry-run", 106),
            ("repair bootloader --dry-run", 107),
        ] {
            let mut args = cmd.split_ascii_whitespace().collect::<Vec<_>>();
            assert_eq!(op(&args, false).unwrap(), expected);
            args.push("--root=/other");
            assert!(op(&args, true).is_err());
        }
        for name in ["systemd", "network", "packages", "initramfs", "bootloader"] {
            assert!(op(&["repair", name, "CONFIRM"], true).is_err());
        }
        let chmod = ["repair", "permissions", "CONFIRM"];
        assert!(op(&chmod, false).is_err());
        assert_eq!(op(&chmod, true).unwrap(), 108);
        for forbidden in [
            "systemctl start",
            "journal boot 4",
            "dnf install",
            "rpm erase",
        ] {
            assert!(op(
                &forbidden.split_ascii_whitespace().collect::<Vec<_>>(),
                true
            )
            .is_err());
        }
    }
    #[test]
    fn network_profile_repairs_only_tighten_read_access() {
        for mode in 0..=0o7777 {
            match mode {
                0o600 | 0o400 => assert!(!keyfile_mode(mode).unwrap()),
                0o640 | 0o604 | 0o644 => assert!(keyfile_mode(mode).unwrap()),
                _ => assert!(keyfile_mode(mode).is_err()),
            }
        }
    }
    #[test]
    fn only_confirmed_fixed_repairs_write() {
        for (i, name) in ["rpmdb", "selinux", "fstab", "desktop"].iter().enumerate() {
            let args = ["repair", *name, "CONFIRM"];
            assert_eq!(
                op(&args, false).unwrap_err().kind(),
                io::ErrorKind::PermissionDenied
            );
            assert_eq!(op(&args, true).unwrap(), 92 + i as u8);
            assert_eq!(
                op(&["repair", name, "--dry-run"], false).unwrap(),
                88 + i as u8
            );
        }
        for bad in [
            &["repair", "fstab"][..],
            &["repair", "fstab", "CONFIRM", "/etc/passwd"],
            &["repair", "desktop", "--force"],
            &["rpm", "history", "-v"],
            &["journal", "failed", "--directory=/"],
            &["disk", "cleanup", "CONFIRM"],
            &["luks", "unlock", "secret"],
            &["repair", "shell", "CONFIRM"],
        ] {
            assert!(op(bad, true).is_err())
        }
        assert!(worker(96).is_err());
    }
    #[test]
    fn no_passphrase_from_console() {
        let mut b = crate::Backend::default();
        b.encrypted = Some("/dev/fixture".into());
        b.network_active = true;
        assert!(run(&mut b, &["luks", "unlock"], true).is_err());
        assert!(run(&mut b, &["luks", "unlock", "secret"], true).is_err());
        assert_eq!(
            run(&mut b, &["luks", "status"], false).unwrap(),
            "LUKS2 locked"
        );
        b.encrypted = None;
        b.device = Some(crate::encrypted::mapping());
        assert!(run(&mut b, &["luks", "status"], false)
            .unwrap()
            .contains("read-only"));
    }
    #[test]
    fn unique_fitted_mount_only() {
        let info = "4 5 8:1 / / rw,nosuid,nodev - ext4 /dev/sda1 rw\n";
        assert_eq!(root_info(info).unwrap(), ("ext4", "sda1"));
        assert!(root_info(&info.repeat(2)).is_err());
        assert!(root_info(&info.replace("nosuid", "suid")).is_err());
        for wrong in ["loop0", "mapper/uke-recovery", "sda1/../sdx"] {
            assert!(root_info(&info.replace("sda1", wrong)).is_err());
        }
        assert!(root_info(&info.replace("ext4", "tmpfs")).is_err());
    }
    #[test]
    fn preserve_calibration_and_custom_fstab_entries() {
        let data="# custom\nPARTLABEL=persist /mnt/vendor/persist ext4 ro,noload,nodev,nosuid,noexec,nofail 0 0\n";
        let root = "PARTLABEL=linux / ext4 defaults,noatime 0 0\n";
        let source = format!("{root}{data}");
        assert_eq!(fstab_plan(&source, "linux", "ext4").unwrap(), source);
        let fixed = fstab_plan(&source, "userdata", "ext4").unwrap();
        assert_eq!(
            fixed,
            format!("PARTLABEL=userdata / ext4 defaults,noatime,x-systemd.growfs 0 0\n{data}")
        );
        for bad in [
            root.repeat(2),
            source.replace("PARTLABEL=linux", "UUID=custom"),
            source.replace("defaults,noatime", "bind"),
            source.replace(" / ", " /home "),
            source.replace("/mnt/vendor/persist", "/"),
            source.replace("PARTLABEL=persist", "PARTLABEL=linux"),
        ] {
            assert!(fstab_plan(&bad, "userdata", "ext4").is_err());
        }
    }
}

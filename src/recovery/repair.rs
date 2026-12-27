// SPDX-License-Identifier: MIT
// The broker and PID 1 never execute commands typed on the repair console.
use crate::{console, fedora, installed, mount_fs, partition, read, Backend, ROOT};
use std::{
    fs::{self, File},
    io::{self, Read},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd},
        unix::{
            fs::{FileTypeExt, MetadataExt},
            net::UnixStream,
        },
    },
    path::Path,
    process::{Command, Stdio},
    time::Duration,
};
const BIND: usize = 4096;
const REMOUNT: usize = 32;
unsafe extern "C" {
    fn unshare(flags: i32) -> i32;
    fn syncfs(fd: i32) -> i32;
    fn capset(header: *const u32, data: *const u32) -> i32;
}
fn ensure(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::ErrorKind::PermissionDenied.into())
    }
}
pub(super) fn local_profile(release: &str, cmd: &str, issuer: bool) -> bool {
    !issuer
        && !cmd
            .split_ascii_whitespace()
            .any(|s| s.starts_with("senemos.boot=provision-"))
        && release
            .lines()
            .filter(|s| s.starts_with("ID="))
            .eq(["ID=uke-recovery"])
}
pub(super) fn local_allowed() -> bool {
    let file = Path::new("/etc/initrd-release");
    file.symlink_metadata()
        .is_ok_and(|m| m.is_file() && m.uid() == 0 && m.mode() & 0o022 == 0)
        && local_profile(
            &read(file),
            &read("/proc/cmdline"),
            !matches!(fs::symlink_metadata("/etc/uke-provision.pem"),Err(e) if e.kind()==io::ErrorKind::NotFound),
        )
}
// Reconcile the node, kernel object and USB lineage before a writable mount.
// Accept only a single, unmounted, unclaimed external partition.
pub(super) fn external_device(dev: &str) -> bool {
    fn validate(dev: &str) -> Option<()> {
        let name = dev.strip_prefix("/dev/")?;
        if !name.starts_with("sd") || !name.bytes().all(|c| c.is_ascii_alphanumeric()) {
            return None;
        }
        let m = fs::symlink_metadata(dev).ok()?;
        let node = Path::new("/sys/class/block")
            .join(name)
            .canonicalize()
            .ok()?;
        let major = (m.rdev() >> 8) & 4095;
        let minor = (m.rdev() & 255) | ((m.rdev() >> 12) & !255);
        let id = format!("{major}:{minor}");
        if !m.file_type().is_block_device()
            || read(node.join("dev")) != id
            || Path::new("/sys/dev/block").join(&id).canonicalize().ok()? != node
            || !node.join("partition").exists()
            || read(node.join("ro")) != "0"
            || fs::read_dir(node.join("holders")).ok()?.next().is_some()
            || !node.ancestors().any(|a| {
                a.join("subsystem")
                    .canonicalize()
                    .is_ok_and(|p| p == Path::new("/sys/bus/usb"))
            })
            || fs::read_to_string("/proc/self/mountinfo")
                .ok()?
                .lines()
                .any(|s| s.split_whitespace().nth(2) == Some(&id))
        {
            return None;
        }
        Some(())
    }
    validate(dev).is_some()
}
// Only file ownership, ordinary discretionary file access and chmod survive
// exec. No capability to mount, create devices, chroot again or trace tasks.
pub(super) unsafe fn restrict() -> bool {
    const FILE_CAPS: u32 = 1 | 2 | 8;
    for bit in 0..64usize {
        if bit < 32 && FILE_CAPS & (1 << bit) != 0 {
            continue;
        }
        if crate::prctl(24, bit, 0usize, 0usize, 0usize) != 0 {
            if bit > 40 && io::Error::last_os_error().raw_os_error() == Some(22) {
                break;
            }
            return false;
        }
    }
    let header = [0x20080522u32, 0];
    let caps = [FILE_CAPS, FILE_CAPS, 0, 0, 0, 0];
    capset(header.as_ptr(), caps.as_ptr()) == 0
}
fn isolate() -> io::Result<()> {
    // New mount, PID, network, IPC and UTS namespaces. No propagation.
    ensure(unsafe { unshare(0x20000 | 0x20000000 | 0x40000000 | 0x08000000 | 0x04000000) } == 0)?;
    ensure(mount_fs("", "/", "", 0x40000 | 0x4000, ""))
}
fn view(src: &str) -> io::Result<()> {
    // A plain (non-recursive) bind excludes e.g. a mounted ESP or shared
    // storage. Never pass a user-selected path or inherit another mount.
    ensure(
        mount_fs(src, "/tmp", "", BIND, "") && mount_fs("", "/tmp", "", BIND | REMOUNT | 2 | 4, ""),
    )?;
    let base = Path::new("/tmp");
    let m = base.metadata()?;
    ensure(m.is_dir() && m.uid() == 0 && m.mode() & 0o022 == 0)?;
    for part in [
        "dev",
        "proc",
        "sys",
        "boot",
        "efi",
        "run",
        "tmp",
        "var/tmp",
        "home",
        "root",
        "mnt",
        "media",
        "persist",
        "firmware",
        "vendor",
        "var/lib/uke-recovery",
        "var/lib/uke-usb-policy",
    ] {
        let p = base.join(part);
        match p.symlink_metadata() {
            Err(e)
                if e.kind() == io::ErrorKind::NotFound
                    && !matches!(part, "dev" | "tmp" | "proc" | "sys" | "run") =>
            {
                continue
            }
            Err(e) => return Err(e),
            Ok(m) => ensure(m.is_dir() && p.canonicalize()? == p)?,
        }
        let path = p.to_str().unwrap();
        if part == "dev" {
            ensure(mount_fs("tmpfs", path, "tmpfs", 14, "size=64k,mode=0755"))?;
            for name in ["null", "zero", "random", "urandom", "tty"] {
                let dst = format!("{path}/{name}");
                File::create_new(&dst)?;
                ensure(mount_fs(&format!("/dev/{name}"), &dst, "", BIND, ""))?;
            }
        } else if part == "tmp" || part == "var/tmp" {
            ensure(mount_fs("tmpfs", path, "tmpfs", 14, "size=64m,mode=1777"))?;
        } else {
            ensure(mount_fs("tmpfs", path, "tmpfs", 15, "size=4k,mode=0000"))?;
        }
    }
    let shell = base.join("usr/bin/bash");
    let m = shell.symlink_metadata()?;
    ensure(
        shell.canonicalize()? == shell
            && m.is_file()
            && m.uid() == 0
            && m.mode() & 0o7022 == 0
            && m.mode() & 0o111 != 0,
    )?;
    Ok(())
}
fn serve(socket: UnixStream, root: &str) -> io::Result<()> {
    view(root)?;
    let fs = File::open("/tmp")?;
    let result = console::repair(socket);
    ensure(unsafe { syncfs(fs.as_raw_fd()) } == 0)?;
    result
}
pub(super) fn run(socket: UnixStream, dev: Option<&str>) -> io::Result<()> {
    isolate()?;
    if let Some(dev) = dev {
        ensure(partition().as_deref() == Some(dev))?;
        fs::create_dir_all("/dev/pts")?;
        ensure(mount_fs(
            "devpts",
            "/dev/pts",
            "devpts",
            2 | 8,
            "mode=0620,ptmxmode=0666",
        ))?;
        // Fresh mount only inside the broker. ext4 may replay its journal.
        ensure(crate::volume::mount(dev, 2 | 4))?;
        ensure(read("/system/usr/lib/fedora-release").starts_with("Fedora "))?;
        serve(socket, ROOT)
    } else {
        serve(socket, "/")
    }
}
pub(super) fn offline_broker(dev: &str) -> io::Result<()> {
    ensure(
        fs::read_link("/proc/1/exe")? == Path::new("/init")
            && std::env::current_exe()? == Path::new("/init"),
    )?;
    run(unsafe { UnixStream::from_raw_fd(0) }, Some(dev))
}
pub(super) fn correct_root(device: &str) -> bool {
    checked_root(device,false)
}
pub(super) fn checked_root(device:&str,write:bool)->bool{
    let Ok(block) = fs::symlink_metadata(device) else {
        return false;
    };
    let Ok(root) = fs::symlink_metadata(ROOT) else {
        return false;
    };
    if !block.file_type().is_block_device() || !root.is_dir() {
        return false;
    }
    let mounts = read("/proc/self/mountinfo");
    let mut matched = mounts
        .lines()
        .filter(|l| l.split_ascii_whitespace().nth(4) == Some(ROOT));
    let Some(line) = matched.next() else {
        return false;
    };
    let Some(flags) = line.split_ascii_whitespace().nth(5) else {
        return false;
    };
    matched.next().is_none()
        && ((line.contains(" - ext4 ") && root.dev() == block.rdev())
            || crate::volume::btrfs(device))
        && [if write {"rw"} else {"ro"}, "nodev", "nosuid", "noexec"]
            .iter()
            .all(|f| flags.split(',').any(|s| s == *f))
}
pub(super) fn start(b: &mut Backend, user: Option<&str>) -> i32 {
    start_mode(b, user, false)
}
pub(super) fn start_mode(b: &mut Backend, user: Option<&str>, offline: bool) -> i32 {
    let Some(dev) = b.device.clone() else {
        return 4;
    };
    if std::process::id() != 1
        || partition().as_ref() != Some(&dev)
        || !correct_root(&dev)
        || b.session.is_some()
        || b.sharing
    {
        crate::recovery_log::note("service start refused: root or session check");
        return 4;
    }
    let owner=if let Some(name)=user {
        let Ok(who)=crate::fedora::account_at(name,Path::new(ROOT)) else{return 4};
        Some((who.uid, who.gid))
    }else{None};
    let media = b.media_requested;
    b.logout();
    let Ok((mut socket, other)) = UnixStream::pair() else {
        return 4;
    };
    if socket
        .set_read_timeout(Some(Duration::from_secs(if user.is_some() {
            25
        } else {
            8
        })))
        .is_err()
    {
        return 4;
    }
    // Short-lived filesystem references can outlast the reaped worker.
    // Never lazily detach a busy mount before the writable session.
    for attempt in 0..=5 {
        if unsafe { crate::umount(c"/system".as_ptr()) } == 0 { break; }
        let errno = std::io::Error::last_os_error().raw_os_error();
        if errno != Some(16) || attempt == 5 {
            crate::recovery_log::note(&format!("service start refused: unmount errno={errno:?}"));
            return 4;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    b.repair_active = true;
    let files = if owner.is_some() { UnixStream::pair().ok() } else { None };
    let output = if let Some((client, worker)) = files {
        if client.set_read_timeout(Some(Duration::from_secs(3))).is_ok() &&
           client.set_write_timeout(Some(Duration::from_secs(2))).is_ok() {
            b.network_files = Some(crate::fedora::Link(client));
        }
        Stdio::from(OwnedFd::from(worker))
    } else { Stdio::null() };
    b.network_owner=owner;
    b.network_active = user.is_some();
    let args = match user {
        Some(name) => vec![
            if offline {
                "--files-only"
            } else if media {
                "--network-usb"
            } else {
                "--network-offline"
            },
            dev.as_str(),
            name,
        ],
        None => vec!["--repair-offline", dev.as_str()],
    };
    let child = Command::new("/init")
        .env_clear()
        .args(args)
        .stdin(Stdio::from(OwnedFd::from(other)))
        .stdout(output)
        .stderr(Stdio::null())
        .spawn();
    let mut code = [1];
    if let Ok(child) = child {
        b.offline_child = Some(child);
        if b.network_active || (socket.read_exact(&mut code).is_ok() && code == [0]) {
            b.link = Some(fedora::Link(socket));
            b.sharing = true;
            return 0;
        }
    }
    drop(socket);
    finish(b);
    4
}
pub(super) fn finish(b: &mut Backend) {
    if !b.repair_active {
        return;
    }
    b.network_files = None;
    b.link = None;
    b.sharing = false;
    if let Some(mut child) = b.offline_child.take() {
        if b.network_active {
            let ok = child.wait().is_ok_and(|s| s.success());
            crate::recovery_log::note(&format!("network session exit success={ok}"));
            crate::hardware_status();
        } else {
            for _ in 0..100 {
                if matches!(child.try_wait(), Ok(Some(_))) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            if !matches!(child.try_wait(), Ok(Some(_))) {
                let _ = child.kill();
            }
            let _ = child.wait();
        }
    }
    if b.guest_active {
        b.guest_active=false;
        b.network_owner=None;
        b.network_active=false;
        b.repair_active=false;
        return;
    }
    b.network_owner=None;
    b.network_active = false;
    b.repair_active = false;
    b.users.clear();
    // After the private namespace is gone, require a fresh, read-only,
    // noexec, journal-disabled installation check before further operations.
    if partition() != b.device || !b.device.as_deref().is_some_and(installed) {
        b.device = None;
        b.layout_frozen = true;
    }
}
// SPDX-License-Identifier: MIT
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checking_footer_during_login_preserves_the_pending_repair() {
        {
            let mut b = Backend {
                touched: true,
                repair_ready: true,
                ..Default::default()
            };
            assert_eq!(crate::status(&mut b, 12), 0);
            assert!(b.repair_ready);
            assert_eq!(
                crate::action(&mut b, 53, std::ptr::null(), std::ptr::null()),
                0
            );
            assert!(!b.repair_ready);
        }
    }
    #[test]
    fn repair_requires_separate_consent_and_login() {
        use crate::{action, status, Backend};
        use std::ptr::null;
        {
            let mut b = Backend {
                ..Default::default()
            };
            for i in [65, 66] {
                assert_ne!(action(&mut b, i, null(), null()), 0);
            }
            assert_eq!(action(&mut b, 50, null(), null()), 0);
            assert_ne!(action(&mut b, 66, c"admin".as_ptr(), c"pw".as_ptr()), 0);
            assert_eq!(status(&mut b, 8), -1);
            assert_eq!(action(&mut b, 53, null(), null()), 0);
            assert!(!b.repair_ready);
            for i in 67..=69 {
                assert_ne!(action(&mut b, i, null(), null()), 0);
            }
        }
    }
    #[test]
    fn unique_root_and_profile() {
        let choose = |pairs: &[(&str, &str)]| {
            crate::choose_partition(
                pairs
                    .iter()
                    .map(|(label, lun)| {
                        (label.to_string(), lun.to_string(), format!("{lun}/{label}"))
                    })
                    .collect(),
            )
        };
        for label in ["linux", "userdata"] {
            assert_eq!(choose(&[(label, "a")]), Some(format!("a/{label}")));
        }
        assert_eq!(
            choose(&[("userdata", "a"), ("linux", "a")]),
            Some("a/linux".into())
        );
        for bad in [
            [("linux", "a"), ("linux", "a")],
            [("userdata", "b"), ("linux", "a")],
            [("userdata", "a"), ("userdata", "a")],
        ] {
            assert_eq!(choose(&bad), None);
        }
        assert!(local_profile("ID=uke-recovery\n", "quiet", false));
        assert!(!local_profile("ID=uke-recovery\n", "quiet", true));
        assert!(!local_profile(
            "ID=uke-recovery\n",
            "senemos.boot=provision-write-v1",
            false
        ));
        assert!(!local_profile("ID=uke-recovery\nID=fedora", "", false));
    }
}

#[cfg(test)]
#[test]
#[ignore = "private native mount, PID and user namespaces"]
fn unprivileged_terminal_repair() {
    use std::io::Write;
    if let Some(dir) = std::env::var_os("UKE_REPAIR_TEST") {
        isolate().expect("unshare");
        let socket = unsafe { UnixStream::from_raw_fd(0) };
        serve(socket, dir.to_str().unwrap()).expect("view and PTY");
        return;
    }
    let path = std::env::temp_dir().join(format!("uke-repair-{}", std::process::id()));
    fs::create_dir(&path).unwrap();
    for sub in [
        "tmp", "run", "home", "boot", "proc", "dev", "sys", "etc", "usr/bin",
    ] {
        fs::create_dir_all(path.join(sub)).unwrap();
    }
    fs::write(path.join("etc/fixture"), "old").unwrap();
    fs::write(path.join("boot/protected"), "intact").unwrap();
    let mut paths = vec!["/usr/bin/bash".to_owned(), "/usr/bin/sleep".to_owned()];
    let deps = Command::new("/usr/bin/ldd")
        .arg("/usr/bin/bash")
        .env_remove("LD_LIBRARY_PATH")
        .output()
        .unwrap();
    assert!(deps.status.success());
    paths.extend(
        String::from_utf8(deps.stdout)
            .unwrap()
            .split_whitespace()
            .filter(|w| w.starts_with('/'))
            .map(str::to_owned),
    );
    for src in paths {
        let dst = path.join(src.trim_start_matches('/'));
        fs::create_dir_all(dst.parent().unwrap()).unwrap();
        fs::copy(src, dst).unwrap();
    }
    let (mut client, worker) = UnixStream::pair().unwrap();
    client
        .set_read_timeout(Some(Duration::from_secs(6)))
        .unwrap();
    let mut child = Command::new("unshare")
        .args(["--map-auto", "--map-root-user", "--mount"])
        .arg(std::env::current_exe().unwrap())
        .args([
            "--ignored",
            "--exact",
            "repair::unprivileged_terminal_repair",
            "--nocapture",
        ])
        .env("UKE_REPAIR_TEST", &path)
        .stdin(Stdio::from(OwnedFd::from(worker)))
        .spawn()
        .unwrap();
    let mut ok = [9];
    client.read_exact(&mut ok).unwrap();
    assert_eq!(ok, [0]);
    client.write_all(b"(trap '' HUP; printf started >/etc/background; /usr/bin/sleep 0.4; printf leak >/etc/late) & while [[ ! -f /etc/background ]]; do :; done; printf 'uid-%s-pid-%s' \"$UID\" \"$$\" >/etc/fixture; [[ ! -e /boot/protected && ! -e /proc/1 && ! -e /dev/sda ]] && printf 'ready-%d\\n' 42\r").unwrap();
    let mut bytes = [0; 4096];
    let mut n = 0;
    while !String::from_utf8_lossy(&bytes[..n]).contains("ready-42") {
        let count = client.read(&mut bytes[n..]).unwrap();
        assert_ne!(count, 0);
        n += count;
    }
    drop(client);
    assert!(child.wait().unwrap().success());
    assert_eq!(read(path.join("etc/fixture")), "uid-0-pid-1");
    assert_eq!(read(path.join("boot/protected")), "intact");
    std::thread::sleep(Duration::from_millis(500));
    assert_eq!(read(path.join("etc/background")), "started");
    assert!(!path.join("etc/late").exists());
    fs::remove_dir_all(path).unwrap();
}
pub(super) fn network_broker(dev: &str, user: &str) -> io::Result<()> {
    ensure(
        local_allowed()
            && fs::read_link("/proc/1/exe")? == Path::new("/init")
            && std::env::current_exe()? == Path::new("/init")
            && partition().as_deref() == Some(dev),
    )?;
    for module in fs::read_to_string("/network-modules")?.lines() {
        ensure(crate::run("/bin/modprobe", &[module]))?;
    }
    crate::ramnet::run(unsafe { UnixStream::from_raw_fd(0) }, user, dev)
}

pub(super) fn guest(b:&mut Backend)->i32 {
    if !b.standalone() || !b.touched || b.sharing {return 9;}
    b.logout();
    let Ok((a,c))=UnixStream::pair() else{return 4};
    let Ok(child)=Command::new("/init").env_clear().arg("--ram-network")
        .stdin(Stdio::from(OwnedFd::from(c))).stdout(Stdio::null()).stderr(Stdio::null()).spawn() else{return 4};
    b.offline_child=Some(child);
    b.guest_active=true;
    b.repair_active=true;
    b.network_active=true;
    b.network_owner=Some((1000,1000));
    b.link=Some(fedora::Link(a));
    b.sharing=true;
    0
}
pub(super) fn guest_broker()->io::Result<()>{
    ensure(local_allowed() && fs::read_link("/proc/1/exe")?==Path::new("/init") && std::env::current_exe()?==Path::new("/init"))?;
    for module in fs::read_to_string("/network-modules")?.lines(){ensure(crate::run("/bin/modprobe",&[module]))?;}
    crate::ramnet::standalone(unsafe{UnixStream::from_raw_fd(0)})
}

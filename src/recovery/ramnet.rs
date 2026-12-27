// SPDX-License-Identifier: MIT
// The authenticated, single-threaded /init child owns this mount namespace.
// The UI remains in the initramfs. Only the PID namespace init enters Fedora.
use crate::{mount_fs, ROOT};
use std::{
    ffi::c_char,
    fs::{self, File},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::{
            fs::{symlink, MetadataExt},
            net::UnixStream,
        },
    },
    path::Path,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

unsafe extern "C" {
    fn unshare(flags: i32) -> i32;
    fn fork() -> i32;
    fn waitpid(pid: i32, status: *mut i32, options: i32) -> i32;
    fn chroot(path: *const c_char) -> i32;
    fn syncfs(fd: i32) -> i32;
    fn close_range(first: u32, last: u32, flags: u32) -> i32;
    fn inotify_init1(flags: i32) -> i32;
    fn inotify_add_watch(fd: i32, path: *const c_char, mask: u32) -> i32;
    fn _exit(status: i32) -> !;
}

const BIND: usize = 4096;
const SAFE: usize = 2 | 4 | 8; // nosuid,nodev,noexec
const RO_BIND: usize = BIND | 32 | SAFE | 1;

// Do not load the installed system bus activation directories. No service
// helper, systemd, user bus or polkit is needed for root-only operations.
const BUS: &str = r#"<busconfig>
<type>system</type>
<user>dbus</user>
<auth>EXTERNAL</auth>
<listen>unix:path=/run/dbus/system_bus_socket</listen>
<policy context="default">
  <deny user="*"/>
  <allow user="root"/>
</policy>
<policy user="root">
  <allow own="*"/>
  <allow send_destination="*"/>
  <allow receive_sender="*"/>
</policy>
</busconfig>"#;

const NM: &str = "[main]
plugins=keyfile
auth-polkit=root-only
dhcp=internal
dns=default
rc-manager=unmanaged
systemd-resolved=false
hostname-mode=none
no-auto-default=*
[device]
wifi.backend=wpa_supplicant
[connectivity]
enabled=false
";

fn check(value: i32) -> io::Result<i32> {
    if value < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(value)
    }
}
fn ensure(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::ErrorKind::PermissionDenied.into())
    }
}
fn mount(source: &str, target: &str, kind: &str, flags: usize, opts: &str) -> io::Result<()> {
    if mount_fs(source, target, kind, flags, opts) {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

fn devices() -> io::Result<()> {
    mount("tmpfs", "/system/dev", "tmpfs", SAFE, "size=128k,mode=0755")?;
    for name in ["null", "zero", "full", "tty", "random", "urandom"] {
        let target = format!("/system/dev/{name}");
        File::create_new(&target)?;
        mount(&format!("/dev/{name}"), &target, "", BIND, "")?;
    }
    fs::create_dir("/system/dev/pts")?;
    mount(
        "devpts",
        "/system/dev/pts",
        "devpts",
        2 | 8,
        "newinstance,mode=0620,ptmxmode=0666",
    )?;
    symlink("pts/ptmx", "/system/dev/ptmx")?;
    symlink("/proc/self/fd", "/system/dev/fd")?;
    for (fd, name) in ["stdin", "stdout", "stderr"].iter().enumerate() {
        symlink(format!("fd/{fd}"), format!("/system/dev/{name}"))?;
    }
    fs::create_dir("/system/dev/shm")?;
    mount(
        "tmpfs",
        "/system/dev/shm",
        "tmpfs",
        SAFE,
        "size=16m,mode=1777",
    )
}

pub static OFFLINE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
pub static MEDIA: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
fn view() -> io::Result<()> {
    for dir in [
        "dev", "proc", "sys", "run", "tmp", "etc", "usr", "usr/lib", "usr/bin",
        "var", "var/lib", "var/lib/NetworkManager",
    ] {
        let m = fs::symlink_metadata(format!("{ROOT}/{dir}"))?;
        ensure(m.is_dir() && m.uid() == 0 && (dir == "tmp" || m.mode() & 0o022 == 0))?;
    }
    for dir in ["boot", "efi", "persist", "firmware", "vendor"] {
        let path = format!("{ROOT}/{dir}");
        match fs::symlink_metadata(&path) {
            Ok(m) => ensure(m.is_dir())?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        }
        mount("tmpfs", &path, "tmpfs", SAFE | 1, "size=4k,mode=0000")?;
    }
    devices()?;
    mount("tmpfs", "/system/run", "tmpfs", SAFE, "size=64m,mode=0755")?;
    let history=crate::wifi::history();
    // --state-file only redirects the radio settings. Leases, timestamps,
    // observed access points and the machine secret use a separate directory.
    // Keep them in this namespace without hiding the saved profiles in /etc.
    mount(
        "tmpfs",
        "/system/var/lib/NetworkManager",
        "tmpfs",
        SAFE,
        "size=4m,nr_inodes=1024,mode=0700",
    )?;
    if let Some(data)=history {
        fs::write("/system/var/lib/NetworkManager/timestamps",data)?;
    }
    // Pin this session's RAM upload read-only. Never expose the upload directory.
    let zip = "/run/uke-upload/payload.zip";
    if let Ok(meta) = fs::symlink_metadata(zip) {
        if meta.is_file() && meta.uid()==0 && meta.len() <= (150 << 20) {
            let dest = "/system/run/uke-import.zip";
            File::create_new(dest)?;
            mount(zip,dest,"",BIND,"")?;
            mount("",dest,"",RO_BIND,"")?;
        }
    }
    if MEDIA.load(std::sync::atomic::Ordering::Relaxed) {
        if let Some(dev) = crate::reset::media().filter(|d| crate::repair::external_device(d)) {
            let path = "/system/run/uke-usb";
            fs::create_dir(path)?;
            if !mount_fs(&dev, path, "ext4", 14, "")
                && !mount_fs(&dev, path, "exfat", 14, "umask=0077")
            {
                fs::remove_dir(path)?;
            }
        }
    }
    mount("tmpfs", "/system/tmp", "tmpfs", SAFE, "size=128m,mode=1777")?;
    // A non-recursive, read-only sysfs excludes configfs and pstore. It
    // also tells NetworkManager to enumerate links without waiting for udev.
    mount("/sys", "/system/sys", "", BIND, "")?;
    mount("", "/system/sys", "", RO_BIND, "")?;
    mount("proc", "/system/proc", "proc", SAFE, "")?;
    // PAM writes /proc/self/loginuid. Protect global controls separately,
    // leaving network sysctls writable for address configuration.
    for name in [
        "sys",
        "sysrq-trigger",
        "irq",
        "bus",
        "fs",
        "driver",
        "acpi",
        "scsi",
    ] {
        let path = format!("/system/proc/{name}");
        if name == "sys" || Path::new(&path).try_exists()? {
            mount(&path, &path, "", BIND, "")?;
            mount("", &path, "", RO_BIND, "")?;
        }
    }
    mount("/system/proc/sys/net", "/system/proc/sys/net", "", BIND, "")?;
    mount("", "/system/proc/sys/net", "", BIND | 32 | SAFE, "")?;
    std::env::set_current_dir(ROOT)?;
    check(unsafe { chroot(c".".as_ptr()) })?;
    std::env::set_current_dir("/")
}

fn resolver_target(link: &Path) -> io::Result<&'static str> {
    match link.to_str() {
        Some("../run/NetworkManager/resolv.conf" | "/run/NetworkManager/resolv.conf") => {
            Ok("/run/NetworkManager/resolv.conf")
        }
        Some("../run/systemd/resolve/resolv.conf" | "/run/systemd/resolve/resolv.conf") => {
            Ok("/run/systemd/resolve/resolv.conf")
        }
        Some(
            "../run/systemd/resolve/stub-resolv.conf" | "/run/systemd/resolve/stub-resolv.conf",
        ) => Ok("/run/systemd/resolve/stub-resolv.conf"),
        Some(
            "../usr/lib/systemd/resolv.conf"
            | "/usr/lib/systemd/resolv.conf"
            | "/lib/systemd/resolv.conf",
        ) => Ok("/usr/lib/systemd/resolv.conf"),
        _ => Err(io::ErrorKind::InvalidData.into()),
    }
}

fn resolver() -> io::Result<()> {
    const SOURCE: &str = "/run/NetworkManager/resolv.conf";
    let file = "/etc/resolv.conf";
    let target = if fs::symlink_metadata(file)?.is_symlink() {
        resolver_target(&fs::read_link(file)?)?
    } else {
        file
    };
    if target == SOURCE {
        return Ok(());
    }
    if target.starts_with("/run/") {
        fs::create_dir_all("/run/systemd/resolve")?;
        return symlink(SOURCE, target);
    }
    // For regular files a bind of NM's own inode would go stale on atomic
    // rename. Mirror close/rename events into a separate private inode.
    ensure(
        fs::symlink_metadata(target)?.is_file() && fs::canonicalize(target)? == Path::new(target),
    )?;
    let copy = "/run/recovery-resolv.conf";
    File::create_new(copy)?;
    mount(copy, target, "", BIND, "")?;
    mount("", target, "", RO_BIND, "")?;
    let fd = check(unsafe { inotify_init1(0x80000) })?;
    let mut watch = unsafe { File::from_raw_fd(fd) };
    check(unsafe { inotify_add_watch(fd, c"/run/NetworkManager".as_ptr(), 8 | 128 | 512) })?;
    thread::Builder::new().spawn(move || {
        let mut buf = [0; 4096];
        while let Ok(1..) = watch.read(&mut buf) {
            let data = fs::read(SOURCE).unwrap_or_default();
            if fs::write(copy, data).is_err() {
                break;
            }
        }
    })?;
    Ok(())
}

// Allow ordinary file operations, uid/gid changes, network setup, chroot
// and audit writes. Drop SYS_ADMIN at exec, including SSH and DNF helpers.
// The broker can still create a nested PID namespace in pre_exec.
fn exec_cap(cap: usize) -> bool {
    matches!(cap, 0..=8 | 10 | 12 | 13 | 18 | 29 | 31)
}

fn limit() -> io::Result<()> {
    check(unsafe { crate::prctl(38, 1usize, 0usize, 0usize, 0usize) })?;
    for cap in 0..64 {
        if !exec_cap(cap) {
            let r = unsafe { crate::prctl(24, cap, 0usize, 0usize, 0usize) };
            if r < 0 && cap > 40 && io::Error::last_os_error().raw_os_error() == Some(22) {
                break;
            }
            check(r)?;
        }
    }
    Ok(())
}

fn command(bin: &str, args: &[&str]) -> io::Result<Child> {
    Command::new(bin)
        .args(args)
        .env_clear()
        .env("PATH", "/usr/bin:/usr/sbin")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
}

fn running(children: &mut [&mut Child], deadline: Instant) -> io::Result<()> {
    for child in children {
        if child.try_wait()?.is_some() {
            return Err(io::Error::other("Recovery network service stopped"));
        }
    }
    if Instant::now() >= deadline {
        return Err(io::ErrorKind::TimedOut.into());
    }
    thread::sleep(Duration::from_millis(80));
    Ok(())
}

fn nmcli(args: &[&str], deadline: Instant) -> io::Result<bool> {
    let mut child = command("/usr/bin/nmcli", args)?;
    loop {
        if let Some(status) = child.try_wait()? {
            return Ok(status.success());
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(io::ErrorKind::TimedOut.into());
        }
        thread::sleep(Duration::from_millis(40));
    }
}

fn services(socket: UnixStream, user: &str) -> io::Result<()> {
    for dir in [
        "/run/dbus",
        "/run/sshd",
        "/run/lock",
        "/run/NetworkManager",
        "/run/conf.d",
    ] {
        fs::create_dir(dir)?;
    }
    fs::write("/run/system.conf", BUS)?;
    fs::write("/run/NetworkManager.conf", NM)?;
    resolver()?;
    limit()?;
    let until = Instant::now() + Duration::from_secs(12);
    // --config-file selects our system bus instead of --system, which
    // would also enable automatic activation of unrelated Fedora services.
    let mut bus = command(
        "/usr/bin/dbus-daemon",
        &[
            "--config-file=/run/system.conf",
            "--nofork",
            "--nopidfile",
            "--nosyslog",
        ],
    )?;
    while !Path::new("/run/dbus/system_bus_socket").exists() {
        running(&mut [&mut bus], until)?;
    }
    let mut wpa = command("/usr/bin/wpa_supplicant", &["-u", "-s"])?;
    let offline = OFFLINE.load(std::sync::atomic::Ordering::Relaxed);
    if offline {
        // State is private to this service namespace. No automatic connection.
        fs::write("/run/NetworkManager.state", "[main]\nNetworkingEnabled=false\n")?;
    }
    let mut nm = command(
        "/usr/bin/NetworkManager",
        &[
            "--no-daemon",
            "--config=/run/NetworkManager.conf",
            "--config-dir=/run/conf.d",
            "--system-config-dir=/run/conf.d",
            "--intern-config=/run/NetworkManager-intern.conf",
            "--state-file=/run/NetworkManager.state",
        ],
    )?;
    while !nmcli(&["-w", "1", "-t", "-f", "RUNNING", "general"], until)? {
        running(&mut [&mut bus, &mut wpa, &mut nm], until)?;
    }
    running(&mut [&mut bus, &mut wpa, &mut nm], until)?;
    if offline {
        ensure(nmcli(&["-w","2","networking","off"],until)?)?;
    }
    let result = crate::network::serve(socket, user);
    // Flush addresses and disassociate while both managers still run.
    // StateFile is in this private /run so Fedora's radio policy survives.
    let _ = nmcli(
        &["-w", "2", "networking", "off"],
        Instant::now() + Duration::from_secs(3),
    );
    result
}

fn wait(pid: i32) -> io::Result<()> {
    let mut status = 0;
    loop {
        match check(unsafe { waitpid(pid, &mut status, 0) }) {
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
            Ok(_) if status == 0 => return Ok(()),
            Ok(_) => return Err(io::Error::other("Recovery network session failed")),
        }
    }
}

// Called once, before creating any threads, in the dedicated /init broker.
// The kernel reaps even detached services when namespace PID 1 exits. The
// outside parent waits for teardown before syncfs and return to the UI.
fn supervise(socket: UnixStream, user: &str) -> io::Result<()> {
    let (parent, mut child) = UnixStream::pair()?;
    check(unsafe { unshare(0x20000000 | 0x08000000 | 0x04000000) })?;
    let pid = check(unsafe { fork() })?;
    if pid == 0 {
        drop(parent);
        let result = (|| -> io::Result<()> {
            // A write to the already-connected parent closes the fork /
            // PR_SET_PDEATHSIG race even though getppid() is 0 inside.
            check(unsafe { crate::prctl(1, 9usize, 0usize, 0usize, 0usize) })?;
            child.write_all(&[1])?;
            if MEDIA.load(std::sync::atomic::Ordering::Relaxed) {
                crate::vault::raw_attach(child)?;
            } else {
                drop(child);
            }
            check(unsafe { close_range(3, u32::MAX, 4) })?;
            check(unsafe { unshare(0x20000) })?;
            view()?;
            services(socket, user)
        })();
        unsafe { _exit(i32::from(result.is_err())) }
    }
    drop(socket);
    drop(child);
    if MEDIA.load(std::sync::atomic::Ordering::Relaxed) {
        crate::vault::raw_serve(parent);
    }
    wait(pid)
}

pub fn run(socket: UnixStream, user: &str, dev: &str) -> io::Result<()> {
    ensure(crate::partition().as_deref() == Some(dev))?;
    check(unsafe { unshare(0x20000) })?;
    mount("", "/", "", 0x40000 | 0x4000, "")?;
    let block = fs::symlink_metadata(dev)?.rdev();
    let id = format!(
        "{}:{}",
        (block >> 8) & 4095,
        (block & 255) | ((block >> 12) & !255)
    );
    ensure(
        !fs::read_to_string("/proc/self/mountinfo")?
            .lines()
            .any(|l| l.split_whitespace().nth(2) == Some(&id)),
    )?;
    ensure(crate::volume::mount(dev, 2 | 4))?;
    let root = File::open(ROOT)?;
    let result = (|| -> io::Result<()> {
        ensure(
            (root.metadata()?.dev() == block || crate::volume::btrfs(dev))
                && fs::canonicalize("/system/usr/lib/fedora-release")?
                    == Path::new("/system/usr/lib/fedora-release")
                && crate::read("/system/usr/lib/fedora-release").starts_with("Fedora ")
                && crate::auth::admins(Path::new(ROOT), None)
                    .is_some_and(|users| users.iter().any(|s| s == user)),
        )?;
        // PID 1 supplied a second, independent socket on stdout. Mount once
        // and give the file worker the same validated user, never root.
        let id = crate::fedora::account_at(user, Path::new(ROOT))?;
        let worker = check(unsafe { fork() })?;
        if worker == 0 {
            drop(socket);
            let stream = unsafe { UnixStream::from_raw_fd(1) };
            let ok = crate::files::session(stream, id).is_ok();
            unsafe { _exit(i32::from(!ok)) }
        }
        // Do not pass this data channel to NetworkManager or to SSH.
        unsafe extern "C" { fn dup2(old: i32, new: i32) -> i32; }
        check(unsafe { dup2(2, 1) })?;
        let result = supervise(socket, user);
        // PID 1 closes the file socket before closing the network socket.
        let _ = wait(worker);
        result
    })();
    let synced = check(unsafe { syncfs(root.as_raw_fd()) });
    drop(root);
    // The nested mounts died with the inner namespace. Detach the root here.
    check(unsafe { crate::umount(c"/system".as_ptr()) })?;
    synced?;
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fedora_resolver_links() {
        for (link, expected) in [
            (
                "../run/systemd/resolve/stub-resolv.conf",
                "/run/systemd/resolve/stub-resolv.conf",
            ),
            (
                "/run/systemd/resolve/resolv.conf",
                "/run/systemd/resolve/resolv.conf",
            ),
            (
                "/run/NetworkManager/resolv.conf",
                "/run/NetworkManager/resolv.conf",
            ),
            (
                "../usr/lib/systemd/resolv.conf",
                "/usr/lib/systemd/resolv.conf",
            ),
        ] {
            assert_eq!(resolver_target(Path::new(link)).unwrap(), expected);
        }
        for link in [
            "/run/../etc/shadow",
            "../run/../../boot",
            "/dev/null",
            "shadow",
            "/run/dbus/pid",
        ] {
            assert!(resolver_target(Path::new(link)).is_err());
        }
    }

    #[test]
    fn broker_capabilities() {
        for cap in [12, 13, 18] {
            assert!(exec_cap(cap));
        }
        for cap in [16, 17, 19, 21, 22, 27, 38, 39, 40, 41] {
            assert!(!exec_cap(cap));
        }
    }

    #[test]
    fn private_services() {
        for required in [
            "dhcp=internal",
            "dns=default",
            "rc-manager=unmanaged",
            "systemd-resolved=false",
            "plugins=keyfile",
        ] {
            assert!(NM.lines().any(|line| line == required));
        }
        assert!(BUS.contains("<type>system</type>"));
        assert!(!BUS.contains("servicedir"));
        assert!(!BUS.contains("servicehelper"));
        assert!(BUS.contains("<auth>EXTERNAL</auth>"));
    }
}

// Build an empty installation in a private namespace. Never mount a tablet
// partition for a guest, even when a broken or locked installation exists.
pub fn standalone(socket:UnixStream)->io::Result<()> {
    check(unsafe{unshare(0x20000)})?;
    mount("","/","",0x40000|0x4000,"")?;
    mount("tmpfs",ROOT,"tmpfs",SAFE,"mode=0755,size=16m")?;
    for d in ["usr","home/recovery","etc/ssh","etc/pam.d","etc/NetworkManager/system-connections","etc/crypto-policies/back-ends","dev","sys","proc","tmp","run","var/lib/NetworkManager","var/log","var/empty/sshd"]{
        fs::create_dir_all(Path::new(ROOT).join(d))?;
    }
    mount("/guest/usr","/system/usr","",BIND,"")?;
    mount("","/system/usr","",BIND|32|2|4|1,"")?;
    for d in ["bin","lib64","lib"]{symlink(format!("usr/{d}"),Path::new(ROOT).join(d))?;}
    symlink("usr/bin","/system/sbin")?;
    symlink("../run","/system/var/run")?;
    symlink("../run/NetworkManager/resolv.conf","/system/etc/resolv.conf")?;
    mount("tmpfs","/system/home/recovery","tmpfs",SAFE,"mode=0700,size=32m,nr_inodes=2048,uid=1000,gid=1000")?;
    fs::copy("/guest/usr/share/recovery-sshd.conf","/system/etc/crypto-policies/back-ends/opensshserver.config")?;
    let id=fs::read_to_string("/proc/sys/kernel/random/uuid")?.replace('-', "");
    fs::write("/system/etc/machine-id",id)?;
    fs::write("/system/etc/passwd","root:x:0:0::/root:/bin/false\ndbus:x:81:81::/:/bin/false\nsshd:x:74:74::/usr/share/empty.sshd:/bin/false\nrecovery:x:1000:1000::/home/recovery:/usr/bin/uke-guest-shell\n")?;
    fs::write("/system/etc/group","root:x:0:\ndbus:x:81:\nsshd:x:74:\nrecovery:x:1000:\n")?;
    fs::write("/system/etc/nsswitch.conf","passwd: files\ngroup: files\nshadow: files\nhosts: files dns\n")?;
    fs::write("/system/etc/hosts","127.0.0.1 localhost\n")?;
    fs::write("/system/etc/shells","/usr/bin/uke-guest-shell\n")?;
    fs::write("/system/etc/pam.d/sshd","auth required pam_unix.so\naccount required pam_unix.so\nsession required pam_unix.so\npassword required pam_deny.so\n")?;
    // Empty login is an internal sentinel and cannot be a Fedora username.
    supervise(socket,"")
}

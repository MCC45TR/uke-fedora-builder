// SPDX-License-Identifier: MIT
// Offline PC fixture. No physical device or real account can enter this worker.
use std::{ffi::CString, os::unix::net::UnixStream, path::Path};
const ROOT: &str = "/system";
mod online { pub fn check(_: &str, _: impl FnMut(&str) -> std::io::Result<()>) -> std::io::Result<String> { Err(std::io::ErrorKind::PermissionDenied.into()) } }
mod rescue { pub fn worker(_: u8) -> std::io::Result<String> { Err(std::io::ErrorKind::PermissionDenied.into()) } }
fn partition() -> Option<String> {
    None
}
fn read(s: impl AsRef<Path>) -> String {
    std::fs::read_to_string(s).unwrap_or_default()
}
unsafe extern "C" {
    fn mount(
        source: *const i8,
        target: *const i8,
        kind: *const i8,
        flags: usize,
        data: *const i8,
    ) -> i32;
    fn umount(target: *const i8) -> i32;
    fn prctl(option: i32, ...) -> i32;
}
fn mount_fs(dev: &str, target: &str, kind: &str, flags: usize, opts: &str) -> bool {
    let [a, b, c, d] = [dev, target, kind, opts].map(|s| CString::new(s).unwrap());
    unsafe { mount(a.as_ptr(), b.as_ptr(), c.as_ptr(), flags, d.as_ptr()) == 0 }
}
mod files {
    pub fn session(_:std::os::unix::net::UnixStream,_:crate::fedora::Identity)->std::io::Result<()> {
        Err(std::io::ErrorKind::PermissionDenied.into())
    }
}
mod auth {
    use super::*;
    pub fn admins(_: &Path, _: Option<(&str, &std::ffi::CStr)>) -> Option<Vec<String>> {
        None
    }
}
mod reset {
    pub fn media() -> Option<String> {
        None
    }
}
mod repair {
    pub fn external_device(_: &str) -> bool {
        false
    }
}
mod fedora {
    pub struct Identity;
    pub fn account_at(_: &str, _: &std::path::Path) -> std::io::Result<Identity> {
        Err(std::io::ErrorKind::PermissionDenied.into())
    }
}
#[path = "../care.rs"]
pub mod care;
#[path = "../images.rs"]
pub mod images;
#[path = "../maintenance.rs"]
pub mod maintenance;
#[path = "../network.rs"]
pub mod network;
#[path = "../remote.rs"]
pub mod remote;
// The diskless fixture deliberately denies every account. Keep the vault at
// that boundary too so this network-only binary never links a file writer.
mod vault {
    pub fn raw_attach(_: super::UnixStream) -> std::io::Result<()> { Ok(()) }
    pub fn raw_serve(mut parent: super::UnixStream) {
        use std::io::Read;
        let _ = parent.read_exact(&mut [0]);
    }
    pub fn request(_: u8, _: &str, _: &str) -> std::io::Result<String> {
        Err(std::io::ErrorKind::PermissionDenied.into())
    }
}
#[path = "../volume.rs"]
pub mod volume;
#[path = "../wifi.rs"]
pub mod wifi;
pub mod ramnet {
    include!("../ramnet.rs");
    pub fn reject_redirected_state() -> io::Result<()> {
        let path = Path::new("/system/var/lib/NetworkManager");
        let saved = path.with_file_name("saved-state");
        fs::rename(path, &saved)?;
        symlink("saved-state", path)?;
        let pid = check(unsafe { fork() })?;
        if pid == 0 {
            check(unsafe { unshare(0x20000) })?;
            let rejected = matches!(view(), Err(e) if e.kind() == io::ErrorKind::PermissionDenied);
            unsafe { _exit(i32::from(!rejected)) }
        }
        wait(pid)?;
        fs::remove_file(path)?;
        fs::rename(saved, path)
    }

    // Exercise the private view without needing a radio. A write from the
    // broker must disappear on exit, while profiles remain accessible.
    pub fn check_state_mount() -> io::Result<()> {
        let state = Path::new("/var/lib/NetworkManager");
        let underlying = fs::metadata("/system/var/lib/NetworkManager")?.dev();
        let pid = check(unsafe { fork() })?;
        if pid == 0 {
            check(unsafe { unshare(0x20000) })?;
            view()?;
            let meta = fs::metadata(state)?;
            assert_ne!(meta.dev(), underlying);
            assert_eq!(meta.mode() & 0o777, 0o700);
            assert_eq!(fs::read_dir(state)?.count(), 0);
            let mounts = fs::read_to_string("/proc/self/mountinfo")?;
            let mount = mounts.lines().find(|line| {
                line.split_whitespace().nth(4) == state.to_str()
            }).expect("private NetworkManager state mount");
            assert!(mount.contains(" - tmpfs "));
            let flags = mount.split_whitespace().nth(5).unwrap();
            for flag in ["rw", "nosuid", "nodev", "noexec"] {
                assert!(flags.split(',').any(|entry| entry == flag));
            }
            for name in ["timestamps", "seen-bssids", "internal-test.lease", "secret_key"] {
                fs::write(state.join(name), b"temporary")?;
            }
            assert_eq!(fs::read("/etc/NetworkManager/system-connections/profile-marker")?, b"saved");
            unsafe { _exit(0) }
        }
        wait(pid)
    }
    pub fn exercise(s: UnixStream) -> io::Result<()> {
        supervise(s, "demo")
    }
}
fn battery() -> i32 {
    0
}
fn main() {
    use std::io::{Read, Write};
    unsafe extern "C" {
        fn chroot(p: *const i8) -> i32;
        fn fork() -> i32;
        fn waitpid(pid: i32, status: *mut i32, options: i32) -> i32;
    }
    std::env::set_current_dir(std::env::args().nth(1).unwrap()).unwrap();
    assert_eq!(unsafe { chroot(c".".as_ptr()) }, 0);
    let state = Path::new("/system/var/lib/NetworkManager");
    let profiles = Path::new("/system/etc/NetworkManager/system-connections");
    let sentinels = ["timestamps", "seen-bssids", "internal-test.lease", "secret_key"];
    for name in sentinels {
        std::fs::write(state.join(name), b"installed").unwrap();
    }
    std::fs::write(profiles.join("profile-marker"), b"saved").unwrap();
    ramnet::reject_redirected_state().unwrap();
    ramnet::check_state_mount().unwrap();
    let (a, mut b) = UnixStream::pair().unwrap();
    let pid = unsafe { fork() };
    assert!(pid >= 0);
    if pid == 0 {
        drop(a);
        let mut ack = [1];
        b.read_exact(&mut ack).unwrap();
        assert_eq!(ack, [0]);
        for op in [70u8, 1, 2, 6, 10, 9, 11, 12, 53, 71, 70, 71] {
            b.write_all(&[op, 0, 0]).unwrap();
            let mut header = [0; 3];
            b.read_exact(&mut header).unwrap();
            let mut msg = vec![0; u16::from_le_bytes([header[1], header[2]]) as usize];
            b.read_exact(&mut msg).unwrap();
            println!(
                "op={} code={} bytes={} status={}",
                op,
                header[0],
                msg.len(),
                String::from_utf8_lossy(&msg)
                    .chars()
                    .take(82)
                    .collect::<String>()
            );
            if op == 53 {
                assert_eq!(header[0], 1);
                assert_eq!(msg, b"denied");
            }
            if op == 2 {
                assert_eq!(header[0], 1);
                assert_eq!(msg, b"no-radio");
            }
            if matches!(op, 1 | 9 | 10 | 70 | 71) {
                assert_eq!(header[0], 0);
            }
            if matches!(op, 6 | 11 | 12) {
                assert_eq!(header[0], 1);
                assert_eq!(
                    msg,
                    if op == 6 {
                        b"offline".as_slice()
                    } else {
                        b"space".as_slice()
                    }
                );
            }
        }
        drop(b);
        return;
    }
    drop(b);
    ramnet::OFFLINE.store(std::env::var("REGULAR").unwrap() == "1", std::sync::atomic::Ordering::Relaxed);
    ramnet::exercise(a).unwrap();
    let mut status = -1;
    assert_eq!(unsafe { waitpid(pid, &mut status, 0) }, pid);
    assert_eq!(status, 0);
    assert_eq!(std::fs::read_dir("/system/dev").unwrap().count(), 0);
    assert_eq!(std::fs::read_dir(state).unwrap().count(), sentinels.len());
    for name in sentinels {
        assert_eq!(std::fs::read(state.join(name)).unwrap(), b"installed");
    }
    assert_eq!(std::fs::read(profiles.join("profile-marker")).unwrap(), b"saved");
    println!("PASS private network state and retained profiles");
    println!("PASS offline IPC");
}

#[unsafe(no_mangle)]
extern "C" fn oem_import(_: *const u8, _: usize) -> i32 { 1 }

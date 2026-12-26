// SPDX-License-Identifier: MIT
// Offline PC fixture. No physical device or real account can enter this worker.
use std::{ffi::CString, os::unix::net::UnixStream, path::Path};
const ROOT: &str = "/system";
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
    println!("PASS offline IPC");
}

#[unsafe(no_mangle)]
extern "C" fn oem_import(_: *const u8, _: usize) -> i32 { 1 }

// SPDX-License-Identifier: MIT
//! Never re-open a file-manager path as PID 1. Pass the worker's read-only
//! descriptor over its private socket. The recipient must still verify the
//! image format, exact length and digest before any destructive operation.
use super::*;
use std::ffi::c_void;

pub(super) const OPEN: u8 = 22;
const SOL_SOCKET: i32 = 1;
const SCM_RIGHTS: i32 = 1;
const MSG_CMSG_CLOEXEC: i32 = 0x40000000;

// Linux LP64 msghdr, iovec and CMSG_SPACE(sizeof(int)).
#[repr(C)]
struct Vector {
    data: *mut u8,
    len: usize,
}
#[repr(C)]
struct Control {
    len: usize,
    level: i32,
    kind: i32,
    fds: [i32; 2],
}
#[repr(C)]
struct Message {
    name: *mut c_void,
    namelen: u32,
    vector: *mut Vector,
    count: usize,
    control: *mut Control,
    space: usize,
    flags: i32,
}
unsafe extern "C" {
    fn sendmsg(fd: i32, msg: *const Message, flags: i32) -> isize;
    fn recvmsg(fd: i32, msg: *mut Message, flags: i32) -> isize;
    fn fcntl(fd: i32, cmd: i32, ...) -> i32;
}
fn descriptor(socket: &UnixStream, send: Option<&File>) -> io::Result<Option<File>> {
    let mut marker = 1;
    let mut vector = Vector {
        data: &mut marker,
        len: 1,
    };
    let mut control = Control {
        len: 20,
        level: SOL_SOCKET,
        kind: SCM_RIGHTS,
        fds: [send.map_or(-1, AsRawFd::as_raw_fd), -1],
    };
    let mut msg = Message {
        name: std::ptr::null_mut(),
        namelen: 0,
        vector: &mut vector,
        count: 1,
        control: &mut control,
        space: std::mem::size_of::<Control>(),
        flags: 0,
    };
    let fd = socket.as_raw_fd();
    if send.is_some() {
        if unsafe { sendmsg(fd, &msg, 0) } != 1 {
            return Err(error(5));
        }
        return Ok(None);
    }
    if unsafe { recvmsg(fd, &mut msg, MSG_CMSG_CLOEXEC) } != 1
        || msg.space < 20
        || control.level != SOL_SOCKET
        || control.kind != SCM_RIGHTS
        || control.fds[0] < 0
    {
        return Err(error(5));
    }
    let f = unsafe { File::from_raw_fd(control.fds[0]) };
    if control.len >= 24 && control.fds[1] >= 0 {
        drop(unsafe { File::from_raw_fd(control.fds[1]) });
    }
    let flags = unsafe { fcntl(f.as_raw_fd(), 3) }; // F_GETFL
    if marker != 1
        || control.len != 20
        || msg.flags & 8 != 0
        || flags < 0
        || flags & (PATH | 3) != 0
        || Stamp::new(&f.metadata()?)?.dir
    {
        return Err(error(5));
    }
    Ok(Some(f))
}

impl Manager {
    pub(super) fn source_file(&self, src: &str) -> io::Result<(File, Stamp)> {
        let stamp = self.selected(src)?;
        if stamp.dir {
            return Err(error(21));
        }
        let (root, path) = self.resolve(src)?;
        let pin = open(root, &path, PATH)?;
        stamp.verify(&pin)?;
        let f = File::open(handle(&pin))?;
        stamp.verify(&f)?;
        Ok((f, stamp))
    }
}
pub(super) fn serve(socket: &mut UnixStream, manager: &Manager, src: &str) -> io::Result<()> {
    if manager.wire.is_some()
        || manager
            .job
            .as_ref()
            .is_some_and(|j| !matches!(j.lock().unwrap().phase, "done" | "listed"))
    {
        return socket.write_all(&16i32.to_le_bytes());
    }
    match manager.source_file(src) {
        Ok((file, _)) => {
            socket.write_all(&0i32.to_le_bytes())?;
            descriptor(socket, Some(&file))?;
            Ok(())
        }
        Err(e) => socket.write_all(&code(e).to_le_bytes()),
    }
}

fn request(socket: &mut UnixStream, src: &str) -> io::Result<io::Result<File>> {
    socket.write_all(&[OPEN])?;
    send(socket, src.as_bytes())?;
    send(socket, &[])?;
    let mut errno = [0; 4];
    socket.read_exact(&mut errno)?;
    let n = i32::from_le_bytes(errno);
    if n != 0 {
        return Ok(Err(error(n)));
    }
    Ok(Ok(descriptor(socket, None)?.ok_or_else(|| error(5))?))
}

pub(crate) fn image_source(b: &mut Backend, src: &str) -> io::Result<File> {
    if !b.touched
        || b.layout_frozen
        || b.guest_active
        || b.network_active
        || src.len() > 4095
        || !b.authenticated()
    {
        return Err(error(13));
    }
    let channel = b.authorized.as_mut().ok_or_else(|| error(13))?;
    match request(&mut channel.0, src) {
        Ok(file) => file,
        Err(e) => {
            b.authorized = None;
            Err(e)
        }
    }
}

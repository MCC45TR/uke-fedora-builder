// SPDX-License-Identifier: MIT
// Exactly one local, authenticated, unprivileged PTY per service instance.
use crate::fedora::Identity;
use std::{
    ffi::{c_char, c_int},
    fs::File,
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::net::UnixStream,
    },
};
#[repr(C)]
struct Poll {
    fd: i32,
    events: i16,
    ready: i16,
}
#[repr(C)]
struct Size {
    rows: u16,
    cols: u16,
    x: u16,
    y: u16,
}
unsafe extern "C" {
    fn forkpty(fd: *mut c_int, name: *mut c_char, term: *const u8, size: *const Size) -> i32;
    fn setgroups(n: usize, groups: *const u32) -> i32;
    fn getuid() -> u32;
    fn getgroups(n: i32, p: *mut u32) -> i32;
    fn setgid(gid: u32) -> i32;
    fn setuid(uid: u32) -> i32;
    fn chdir(dir: *const c_char) -> i32;
    fn execve(path: *const c_char, args: *const *const c_char, env: *const *const c_char) -> i32;
    fn _exit(code: i32) -> !;
    fn poll(fds: *mut Poll, n: usize, ms: i32) -> i32;
    fn kill(pid: i32, signal: i32) -> i32;
    fn waitpid(pid: i32, status: *mut i32, flags: i32) -> i32;
    fn close_range(first: u32, last: u32, flags: u32) -> i32;
}
struct Guard(i32);
impl Drop for Guard {
    fn drop(&mut self) {
        unsafe {
            kill(self.0, 9);
            waitpid(self.0, std::ptr::null_mut(), 0);
        }
    }
}
#[cfg(test)]
use std::ffi::CString;
#[cfg(test)]
pub fn session(socket: UnixStream, id: Identity, name: &str) -> io::Result<()> {
    let user = CString::new(format!("USER={name}")).unwrap();
    let home = CString::new(format!("HOME=/home/{name}")).unwrap();
    let env = [
        user.as_ptr(),
        home.as_ptr(),
        c"LANG=C.UTF-8".as_ptr(),
        c"TERM=dumb".as_ptr(),
        c"PATH=/usr/bin:/usr/sbin".as_ptr(),
        c"HISTFILE=/dev/null".as_ptr(),
        c"PS1=$ ".as_ptr(),
        std::ptr::null(),
    ];
    let args = [
        c"bash".as_ptr(),
        c"--noprofile".as_ptr(),
        c"--norc".as_ptr(),
        c"-i".as_ptr(),
        std::ptr::null(),
    ];
    let mut master = -1;
    let size = Size {
        rows: 18,
        cols: 72,
        x: 0,
        y: 0,
    };
    let child = unsafe { forkpty(&mut master, std::ptr::null_mut(), std::ptr::null(), &size) };
    if child < 0 {
        return Err(io::Error::last_os_error());
    }
    if child == 0 {
        unsafe {
            if close_range(3, u32::MAX, 0) == 0
                && (setgroups(0, std::ptr::null()) == 0
                    || (id.uid != 0
                        && getuid() == id.uid
                        && getgroups(0, std::ptr::null_mut()) == 0)
                    || cfg!(test) && id.uid != 0)
                && setgid(id.gid) == 0
                && setuid(id.uid) == 0
                && chdir(id.home.as_ptr()) == 0
            {
                execve(c"/usr/bin/bash".as_ptr(), args.as_ptr(), env.as_ptr());
            }
            _exit(126)
        }
    }
    let _guard = Guard(child);
    relay(socket, unsafe { File::from_raw_fd(master) })
}
fn relay(mut socket: UnixStream, mut term: File) -> io::Result<()> {
    let master = term.as_raw_fd();
    socket.set_read_timeout(None)?;
    socket.set_write_timeout(Some(std::time::Duration::from_secs(3)))?;
    socket.write_all(&[0])?;
    let mut fds = [
        Poll {
            fd: master,
            events: 1,
            ready: 0,
        },
        Poll {
            fd: socket.as_raw_fd(),
            events: 1,
            ready: 0,
        },
    ];
    let mut data = [0u8; 4096];
    while unsafe { poll(fds.as_mut_ptr(), 2, 180000) } > 0 {
        if fds.iter().any(|p| p.ready & !1 != 0) {
            break;
        }
        if fds[1].ready != 0 {
            let n = match socket.read(&mut data) {
                Err(e) if e.kind() == io::ErrorKind::ConnectionReset => break,
                result => result?,
            };
            if n == 0 {
                break;
            }
            term.write_all(&data[..n])?;
        }
        if fds[0].ready != 0 {
            let n = term.read(&mut data)?;
            if n == 0 {
                break;
            }
            // The client can close between poll and the final prompt.
            if let Err(e) = socket.write_all(&data[..n]) {
                if matches!(
                    e.kind(),
                    io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionReset
                ) {
                    break;
                }
                return Err(e);
            }
        }
    }
    Ok(())
}

// Enter the isolated repair view only after the broker has unshared the
// mount, PID, IPC and network namespaces. The PTY child is their PID 1.
// Losing the broker or killing that child also terminates all descendants.
pub(super) fn repair(socket: UnixStream) -> io::Result<()> {
    unsafe extern "C" {
        fn write(fd: i32, bytes: *const std::ffi::c_void, len: usize) -> isize;
        fn dup3(fd: i32, new: i32, flags: i32) -> i32;
        fn fcntl(fd: i32, cmd: i32, ...) -> i32;
        fn getpid() -> i32;
    }
    let args = [
        c"bash".as_ptr(),
        c"--noprofile".as_ptr(),
        c"--norc".as_ptr(),
        c"-i".as_ptr(),
        std::ptr::null(),
    ];
    let env = [
        c"HOME=/tmp".as_ptr(),
        c"USER=root".as_ptr(),
        c"PATH=/usr/sbin:/usr/bin".as_ptr(),
        c"LANG=C.UTF-8".as_ptr(),
        c"TERM=dumb".as_ptr(),
        c"HISTFILE=/dev/null".as_ptr(),
        c"PS1=repair # ".as_ptr(),
        std::ptr::null(),
    ];
    let (mut parent, child) = UnixStream::pair()?;
    let ready = child.as_raw_fd();
    let size = Size {
        rows: 18,
        cols: 72,
        x: 0,
        y: 0,
    };
    let mut master = -1;
    let pid = unsafe { forkpty(&mut master, std::ptr::null_mut(), std::ptr::null(), &size) };
    if pid < 0 {
        return Err(io::Error::last_os_error());
    }
    if pid == 0 {
        unsafe {
            // fd 3 is solely the close-on-exec acknowledgement pipe.
            if (ready == 3 || dup3(ready, 3, 0o2000000) == 3)
                && close_range(4, u32::MAX, 0) == 0
                && getpid() == 1
                && crate::prctl(1, 9usize, 0usize, 0usize, 0usize) == 0
                && crate::prctl(38, 1usize, 0usize, 0usize, 0usize) == 0
                && setgroups(0, std::ptr::null()) == 0
                && setgid(0) == 0
                && setuid(0) == 0
                && chroot(c"/tmp".as_ptr()) == 0
                && chdir(c"/".as_ptr()) == 0
                && crate::repair::restrict()
                && write(3, [1u8].as_ptr().cast(), 1) == 1
            {
                execve(c"/usr/bin/bash".as_ptr(), args.as_ptr(), env.as_ptr());
                write(3, [2u8].as_ptr().cast(), 1);
            }
            _exit(126)
        }
    }
    let _guard = Guard(pid);
    if unsafe { fcntl(master, 4, 0o4000) } < 0 {
        unsafe {
            drop(File::from_raw_fd(master));
        }
        return Err(io::Error::last_os_error());
    }
    let term = unsafe { File::from_raw_fd(master) };
    drop(child);
    parent.set_read_timeout(Some(Duration::from_secs(4)))?;
    let mut ack = [0];
    parent.read_exact(&mut ack)?;
    if ack != [1] || parent.read(&mut ack)? != 0 {
        return Err(denied());
    }
    relay(socket, term)
}
// Separate, read-only command interpreter. It never starts code, a loader,
// or a shell from the target filesystem, even after dropping privileges.
use crate::files::{open, valid, DIR, PATH};
use std::{fs, os::unix::fs::MetadataExt, path::Path, time::Duration};
unsafe extern "C" {
    fn getgid() -> u32;
    fn geteuid() -> u32;
    fn getegid() -> u32;
    fn fchdir(fd: i32) -> i32;
    fn chroot(path: *const c_char) -> i32;
    fn dup2(old: i32, new: i32) -> i32;
    fn capset(header: *const u32, data: *const u32) -> i32;
}
fn denied() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}

pub fn inspect(socket: UnixStream, id: Identity, offline: bool) -> io::Result<()> {
    let root = if offline {
        let root = Path::new(crate::ROOT);
        if !root.symlink_metadata()?.is_dir() || root.canonicalize()? != root {
            return Err(denied());
        }
        File::open(root)?
    } else {
        // account_at has already validated a single /home/<login> account.
        let login = id
            .home
            .to_str()
            .ok()
            .and_then(|p| p.strip_prefix("/home/"))
            .filter(|s| valid(s))
            .ok_or_else(denied)?;
        open(&File::open("/home")?, login, DIR)?
    };
    if root.metadata()?.uid() != if offline { 0 } else { id.uid } {
        return Err(denied());
    }
    inspect_root(socket, id, root)
}

// Only the dedicated broker child enters the jail. This function consumes
// fd 0 and closes all outside handles, including the directory used for entry.
fn inspect_root(mut socket: UnixStream, id: Identity, root: File) -> io::Result<()> {
    if socket.as_raw_fd() != 0
        || !(1000..65534).contains(&id.uid)
        || id.gid == 0
        || !root.metadata()?.is_dir()
    {
        return Err(denied());
    }
    let null = fs::OpenOptions::new().write(true).open("/dev/null")?;
    unsafe {
        if crate::prctl(38, 1usize, 0usize, 0usize, 0usize) != 0
            || dup2(null.as_raw_fd(), 1) != 1
            || dup2(null.as_raw_fd(), 2) != 2
            || fchdir(root.as_raw_fd()) != 0
            || chroot(c".".as_ptr()) != 0
            || chdir(c"/".as_ptr()) != 0
        {
            return Err(denied());
        }
    }
    drop(null);
    drop(root);
    // Linux capability ABI v3 uses two sets of three 32-bit masks.
    let caps = [0x20080522u32, 0];
    let empty = [0u32; 6];
    unsafe {
        if close_range(3, u32::MAX, 0) != 0
            || setgroups(0, std::ptr::null()) != 0
            || setgid(id.gid) != 0
            || setuid(id.uid) != 0
            || capset(caps.as_ptr(), empty.as_ptr()) != 0
            || getuid() != id.uid
            || geteuid() != id.uid
            || getgid() != id.gid
            || getegid() != id.gid
            || getgroups(0, std::ptr::null_mut()) != 0
            || crate::prctl(4, 0usize, 0usize, 0usize, 0usize) != 0
            || crate::prctl(39, 0usize, 0usize, 0usize, 0usize) != 1
        {
            return Err(denied());
        }
    }
    #[cfg(test)]
    unsafe {
        unsafe extern "C" {
            fn fcntl(fd: i32, cmd: i32, ...) -> i32;
        }
        assert_eq!(fcntl(99, 1), -1);
        assert_eq!(io::Error::last_os_error().raw_os_error(), Some(9));
    }
    // Acquire the only browsing handle from inside the new root as the user.
    let root = File::open("/")?;
    socket.set_read_timeout(Some(Duration::from_secs(180)))?;
    socket.set_write_timeout(Some(Duration::from_secs(3)))?;
    socket.write_all(b"\0CHROOT  |  read only  |  help\nchroot> ")?;
    let mut dir = String::new();
    let mut line = Vec::new();
    let mut buf = [0; 512];
    let mut overflow = false;
    loop {
        let n = socket.read(&mut buf)?;
        if n == 0 {
            return Ok(());
        }
        let mut reply = String::new();
        for &b in &buf[..n] {
            match b {
                4 => return Ok(()),
                3 | 10 | 13 => {
                    if b == 3 {
                        reply.push_str("^C");
                    }
                    reply.push('\n');
                    if b != 3 {
                        let text = std::str::from_utf8(&line).unwrap_or("").trim();
                        if !overflow && text == "exit" {
                            return Ok(());
                        }
                        if overflow || std::str::from_utf8(&line).is_err() {
                            reply.push_str("Invalid input\n");
                        } else if !text.is_empty() {
                            match builtin(&root, &mut dir, text) {
                                Ok(s) => reply.push_str(&s),
                                Err(_) => reply.push_str("Denied or unavailable"),
                            }
                            reply.push('\n');
                        }
                    }
                    line.clear();
                    overflow = false;
                    reply.push_str("chroot> ");
                }
                8 | 127 => {
                    if line.pop().is_some() {
                        while std::str::from_utf8(&line).is_err() {
                            line.pop();
                        }
                        reply.push('\x08');
                    }
                }
                32..=255 if !overflow && line.len() < 1024 => {
                    line.push(b);
                    if let Ok(s) = std::str::from_utf8(&line) {
                        if let Some(c) = s.chars().last().filter(|c| !c.is_control()) {
                            reply.push(c);
                        }
                    }
                }
                _ => overflow = true,
            }
            if reply.len() > 8192 {
                socket.write_all(reply.as_bytes())?;
                reply.clear();
            }
        }
        socket.write_all(reply.as_bytes())?;
    }
}
pub(super) fn normalized(dir: &str, arg: &str) -> io::Result<String> {
    let mut parts = Vec::new();
    if !arg.starts_with('/') && !dir.is_empty() {
        parts.extend(dir.split('/'));
    }
    for p in arg.split('/') {
        match p {
            "" | "." => (),
            ".." => {
                parts.pop().ok_or_else(denied)?;
            }
            s if valid(s) => parts.push(s),
            _ => return Err(denied()),
        }
    }
    let p = parts.join("/");
    if p.len() > 4095 {
        return Err(denied());
    }
    Ok(p)
}

pub(super) fn builtin(root: &File, dir: &mut String, text: &str) -> io::Result<String> {
    match text {
        "help" => {
            return Ok("pwd  id  ls [path]  cd [path]  stat path  cat path (16 KiB)  exit".into())
        }
        "pwd" => return Ok(format!("/{dir}")),
        "id" => {
            return Ok(format!("uid={} gid={}", unsafe { getuid() }, unsafe {
                getgid()
            }))
        }
        _ => (),
    }
    let (cmd, arg) = text.split_once(' ').unwrap_or((text, ""));
    let p = normalized(
        dir,
        if cmd == "cd" && arg.is_empty() {
            "/"
        } else {
            arg.trim()
        },
    )?;
    match cmd {
        "ls" | "cd" => {
            let target = open(root, &p, DIR)?;
            if cmd == "cd" {
                *dir = p;
                return Ok(format!("/{dir}"));
            }
            // The interpreter runs in a dedicated, single-threaded process.
            // Read through the pinned directory, with no second path lookup.
            if unsafe { fchdir(target.as_raw_fd()) } != 0 {
                return Err(denied());
            }
            let mut rows = Vec::new();
            for (i, entry) in fs::read_dir(".")?.enumerate() {
                if i >= 128 {
                    rows.push("...".into());
                    break;
                }
                let item = entry?;
                let Some(mut n) = item.file_name().into_string().ok().filter(|s| valid(s)) else {
                    continue;
                };
                let kind = item.file_type()?;
                if kind.is_dir() {
                    n.push('/');
                } else if !kind.is_file() {
                    continue;
                }
                rows.push(n);
            }
            rows.sort();
            Ok(rows.join("\n"))
        }
        "stat" | "cat" if !arg.is_empty() => {
            let handle = open(root, &p, PATH)?;
            let m = handle.metadata()?;
            if !m.is_dir() && (!m.is_file() || m.nlink() != 1) {
                return Err(denied());
            }
            if cmd == "stat" {
                return Ok(format!(
                    "{:04o}  uid={} gid={}  {} bytes",
                    m.mode() & 0o7777,
                    m.uid(),
                    m.gid(),
                    m.len()
                ));
            }
            if !m.is_file() {
                return Err(denied());
            }
            let data = open(root, &p, 0o4000 | 0o400)?; // O_NONBLOCK | O_NOCTTY
            let current = data.metadata()?;
            if (current.dev(), current.ino()) != (m.dev(), m.ino()) || current.nlink() != 1 {
                return Err(denied());
            }
            let mut out = String::new();
            data.take(16384).read_to_string(&mut out)?;
            out.retain(|c| !c.is_control() || c == '\n' || c == '\t');
            if m.len() > 16384 {
                out.push_str("\n...");
            }
            Ok(out)
        }
        _ => Err(denied()),
    }
}
#[cfg(test)]
#[test]
#[ignore = "native development PC PTY"]
fn unprivileged_terminal() {
    unsafe extern "C" {
        fn getuid() -> u32;
        fn getgid() -> u32;
    }
    let uid = unsafe { getuid() };
    assert_ne!(uid, 0);
    let id = Identity {
        uid,
        gid: unsafe { getgid() },
        home: CString::new("/tmp").unwrap(),
    };
    let (mut host, server) = UnixStream::pair().unwrap();
    host.set_read_timeout(Some(std::time::Duration::from_secs(4)))
        .unwrap();
    let broker = std::thread::spawn(move || session(server, id, "fixture"));
    let mut ready = [9];
    host.read_exact(&mut ready).unwrap();
    assert_eq!(ready, [0]);
    host.write_all(b"printf 'shell_check_%d\\n' \"$UID\"\r")
        .unwrap();
    let mut data = [0; 2048];
    let mut pos = 0;
    while !String::from_utf8_lossy(&data[..pos]).contains(&format!("shell_check_{uid}")) {
        let n = host.read(&mut data[pos..]).unwrap();
        assert_ne!(n, 0);
        pos += n;
    }
    drop(host);
    broker.join().unwrap().unwrap();
}

#[cfg(test)]
mod chroot_tests {
    use super::*;
    use std::{
        fs,
        os::fd::OwnedFd,
        os::unix::fs::PermissionsExt,
        process::{Command, Stdio},
        time::Duration,
    };
    #[test]
    fn reject_escapes_and_shell_syntax() {
        let mut dir = String::new();
        let path = std::env::temp_dir().join(format!("uke-inspect-{}", std::process::id()));
        fs::create_dir(&path).unwrap();
        let root = File::open(&path).unwrap();
        let _listener = std::os::unix::net::UnixListener::bind(path.join("socket")).unwrap();
        std::os::unix::fs::symlink("/etc/passwd", path.join("link")).unwrap();
        for s in [
            "cd ..",
            "ls ../../",
            "cat ../etc/passwd",
            "ls /../../tmp",
            "sh -c id",
            "ls; id",
            "cat /link",
            "cat /socket",
            "rm -r /",
            "cat /tmp\nfile",
        ] {
            assert!(builtin(&root, &mut dir, s).is_err(), "{s}");
        }
        assert_eq!(builtin(&root, &mut dir, "pwd").unwrap(), "/");
        assert_eq!(normalized("usr/lib", "../bin").unwrap(), "usr/bin");
        assert!(normalized("usr/lib", "../../..").is_err());
        fs::remove_dir_all(path).unwrap();
    }
    #[test]
    #[ignore = "native PC with subordinate user and group maps"]
    fn unprivileged_terminal_chroot() {
        // Launch a dedicated process so that chroot and close_range never
        // affect the rest of the test runner.
        if let Some(root) = std::env::var_os("UKE_CHROOT_FIXTURE") {
            assert_eq!(unsafe { getuid() }, 0);
            let socket = unsafe { UnixStream::from_raw_fd(0) };
            let outside = File::open("/").unwrap();
            assert_eq!(unsafe { dup2(outside.as_raw_fd(), 99) }, 99);
            drop(outside);
            let root = File::open(root).unwrap();
            let id = Identity {
                uid: 1000,
                gid: 1000,
                home: CString::new("/").unwrap(),
            };
            inspect_root(socket, id, root).unwrap();
            return;
        }
        let dir = std::env::temp_dir().join(format!("uke-chroot-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(dir.join("visible"), "visible text").unwrap();
        fs::set_permissions(dir.join("visible"), fs::Permissions::from_mode(0o644)).unwrap();
        fs::write(dir.join("secret"), "protected text").unwrap();
        fs::set_permissions(dir.join("secret"), fs::Permissions::from_mode(0o600)).unwrap();
        std::os::unix::fs::symlink("/etc/passwd", dir.join("escape")).unwrap();
        let (mut host, worker) = UnixStream::pair().unwrap();
        host.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut child = Command::new("unshare")
            .args(["--map-root-user", "--map-auto"])
            .arg(std::env::current_exe().unwrap())
            .args([
                "--ignored",
                "--exact",
                "console::chroot_tests::unprivileged_terminal_chroot",
            ])
            .env("UKE_CHROOT_FIXTURE", &dir)
            .stdin(Stdio::from(OwnedFd::from(worker)))
            .spawn()
            .unwrap();
        let mut ready = [9];
        host.read_exact(&mut ready).unwrap();
        assert_eq!(ready, [0]);
        host.write_all(b"id\rls /\rcat visible\rcat secret\rcat escape\rcat ../../etc/passwd\rignored\x03pwd\r").unwrap();
        let mut reply = Vec::new();
        let mut bytes = [0u8; 512];
        while !reply.ends_with(b"\n/\nchroot> ") {
            let n = host.read(&mut bytes).unwrap();
            assert_ne!(n, 0);
            reply.extend_from_slice(&bytes[..n]);
            assert!(reply.len() < 4096);
        }
        let text = String::from_utf8(reply).unwrap();
        assert!(text.contains("uid=1000 gid=1000") && text.contains("visible text"));
        assert_eq!(text.matches("Denied").count(), 3);
        assert!(!text.contains("protected text") && !text.contains("root:x:"));
        drop(host);
        assert!(child.wait().unwrap().success());
        fs::remove_dir_all(dir).unwrap();
    }
}

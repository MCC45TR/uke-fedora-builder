// SPDX-License-Identifier: MIT
//! USB ACM file transfers. Each reply acknowledges the exact next offset.
//! Both endpoints publish only after comparing a SHA-256 read-back.
use super::{err, frame, read_reply};
use std::{
    ffi::CString,
    fs::{File, OpenOptions},
    io::{self, Read, Seek, SeekFrom, Write},
    os::unix::{ffi::OsStrExt, fs::OpenOptionsExt, io::AsRawFd},
    path::Path,
    process::{Command, Stdio},
};
const MAX: u64 = 32 << 30;
fn invalid() -> io::Error {
    err("Aktarım doğrulanamadı.")
}
fn digest(f: &File) -> io::Result<String> {
    let mut r = f.try_clone()?;
    r.seek(SeekFrom::Start(0))?;
    let result = Command::new("/usr/bin/sha256sum")
        .stdin(Stdio::from(r))
        .output()?;
    let s = std::str::from_utf8(&result.stdout)
        .map_err(|_| invalid())?
        .split_whitespace()
        .next()
        .ok_or_else(invalid)?;
    if !result.status.success() || s.len() != 64 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(invalid());
    }
    Ok(s.into())
}
fn tempfile(dir: &File, size: u64) -> io::Result<File> {
    unsafe extern "C" {
        fn fstatvfs(fd: i32, buf: *mut u64) -> i32;
    }
    let mut v = [0u64; 16];
    if unsafe { fstatvfs(dir.as_raw_fd(), v.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    if size + (1 << 30) > v[1].saturating_mul(v[4]) || (v[5] > 0 && v[7] < 1025) {
        return Err(io::ErrorKind::StorageFull.into());
    }
    let path = format!("/proc/self/fd/{}", dir.as_raw_fd());
    // O_TMPFILE | O_DIRECTORY (Linux)
    #[cfg(target_arch = "aarch64")]
    const DIR: i32 = 1 << 14;
    #[cfg(not(target_arch = "aarch64"))]
    const DIR: i32 = 1 << 16;
    OpenOptions::new()
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(0o20000000 | DIR)
        .open(path)
}
fn publish(dir: &File, file: &File, leaf: &std::ffi::OsStr) -> io::Result<()> {
    unsafe extern "C" {
        fn linkat(
            a: i32,
            p: *const std::ffi::c_char,
            b: i32,
            q: *const std::ffi::c_char,
            flags: i32,
        ) -> i32;
    }
    let p = CString::new(format!("/proc/self/fd/{}", file.as_raw_fd())).unwrap();
    let q = CString::new(leaf.as_bytes()).map_err(|_| invalid())?;
    if unsafe { linkat(-100, p.as_ptr(), dir.as_raw_fd(), q.as_ptr(), 0x400) } != 0 {
        return Err(io::Error::last_os_error());
    }
    dir.sync_all()
}
fn transfer(
    push: bool,
    local: &Path,
    chunk: usize,
    mut call: impl FnMut(&str) -> io::Result<String>,
) -> io::Result<String> {
    if push {
        let mut f = OpenOptions::new()
            .read(true)
            .custom_flags(0x800)
            .open(local)?;
        let meta = f.metadata()?;
        let size = meta.len();
        if !meta.is_file() || size > MAX || chunk == 0 {
            return Err(invalid());
        }
        let sha = digest(&f)?;
        f.seek(SeekFrom::Start(0))?;
        if call(&format!("start:{size}:{sha}"))? != format!("ready:{size}") {
            return Err(invalid());
        }
        let mut buf = vec![0; chunk];
        let mut pos = 0;
        while pos < size {
            let n = (size - pos).min(chunk as u64) as usize;
            f.read_exact(&mut buf[..n])?;
            let mut msg = format!("{pos}:");
            for b in &buf[..n] {
                use std::fmt::Write;
                write!(msg, "{b:02x}").unwrap();
            }
            pos += n as u64;
            if call(&msg)? != format!("wrote:{pos}") {
                return Err(invalid());
            }
        }
        if call("finish")? != format!("done:{sha}") {
            return Err(invalid());
        }
        Ok(sha)
    } else {
        let leaf = local.file_name().ok_or_else(invalid)?;
        if local.try_exists()? {
            return Err(io::ErrorKind::AlreadyExists.into());
        }
        let dir = File::open(
            local
                .parent()
                .filter(|d| !d.as_os_str().is_empty())
                .unwrap_or(Path::new(".")),
        )?;
        let size = call("start")?
            .strip_prefix("ready:")
            .and_then(|s| s.parse::<u64>().ok())
            .filter(|n| *n <= MAX)
            .ok_or_else(invalid)?;
        let mut f = tempfile(&dir, size)?;
        let mut pos = 0;
        while pos < size {
            let reply = call(&format!("{pos}:"))?;
            let (next, hex) = reply.split_once(':').ok_or_else(invalid)?;
            let n = hex.len() / 2;
            if n == 0
                || n > 12000
                || hex.len() != n * 2
                || !hex.bytes().all(|b| b.is_ascii_hexdigit())
            {
                return Err(invalid());
            }
            pos += n as u64;
            if pos > size || next != pos.to_string() {
                return Err(invalid());
            }
            let bytes = (0..hex.len())
                .step_by(2)
                .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).map_err(|_| invalid()))
                .collect::<io::Result<Vec<_>>>()?;
            f.write_all(&bytes)?;
        }
        f.sync_all()?;
        let sha = digest(&f)?;
        if call("finish")? != format!("done:{sha}") {
            return Err(invalid());
        }
        publish(&dir, &f, leaf)?;
        Ok(sha)
    }
}
pub(super) fn run(tty: &mut File, args: &[String]) -> io::Result<bool> {
    if args.len() < 2 || args[0] != "files" || !matches!(args[1].as_str(), "push" | "pull") {
        return Ok(false);
    }
    if args.len() != 4 {
        return Err(err(
            "files pull home/path LOCAL | files push LOCAL home/path",
        ));
    }
    let push = args[1] == "push";
    let (local, remote) = if push {
        (&args[2], &args[3])
    } else {
        (&args[3], &args[2])
    };
    let prefix = frame(&[args[0].clone(), args[1].clone(), remote.clone()])?;
    let chunk = 492usize.saturating_sub(prefix.len()) / 2;
    let mut call = |msg: &str| {
        let cmd = frame(&[
            args[0].clone(),
            args[1].clone(),
            remote.clone(),
            msg.to_owned(),
        ])?;
        tty.write_all(format!("{cmd}\r").as_bytes())?;
        let reply = read_reply(tty)?;
        if reply.starts_with("ukerec:")
            || reply.starts_with("error:")
            || reply.starts_with("failed:")
        {
            return Err(err(&reply));
        }
        Ok(reply)
    };
    match transfer(push, Path::new(local), chunk, &mut call) {
        Ok(sha) => println!("SHA256 {sha}"),
        Err(e) => {
            let _ = call("abort");
            return Err(e);
        }
    }
    Ok(true)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checked_pc_transfer() {
        let dir = std::env::temp_dir().join(format!("uke-transfer-test-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let path = dir.join("a");
        let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        let pull = |sum: &str| {
            transfer(false, &path, 2, |msg| {
                Ok(match msg {
                    "start" => "ready:3".into(),
                    "0:" => "2:6162".into(),
                    "2:" => "3:63".into(),
                    "finish" => format!("done:{sum}"),
                    _ => panic!("unexpected command"),
                })
            })
        };
        assert!(pull("incorrect").is_err());
        assert!(!path.exists());
        assert_eq!(pull(sha).unwrap(), sha);
        assert!(pull(sha).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), b"abc");
        assert_eq!(
            transfer(true, &path, 2, |msg| Ok(match msg {
                _ if msg == format!("start:3:{sha}") => "ready:3".into(),
                "0:6162" => "wrote:2".into(),
                "2:63" => "wrote:3".into(),
                "finish" => format!("done:{sha}"),
                _ => panic!("unexpected command"),
            }))
            .unwrap(),
            sha
        );
        std::fs::remove_dir_all(dir).unwrap();
    }
}

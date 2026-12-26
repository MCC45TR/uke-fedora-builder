// SPDX-License-Identifier: MIT
//! Runs inside the unprivileged file worker. SHA-256 uses the same OpenSSL
//! library as the shell. No path or file content goes to a subprocess.
use super::*;
use std::{
    ffi::c_void,
    io::{Seek, SeekFrom},
    os::unix::fs::OpenOptionsExt,
};

type Ptr = *mut c_void;
unsafe extern "C" {
    fn EVP_MD_CTX_new() -> Ptr;
    fn EVP_MD_CTX_free(p: Ptr);
    fn EVP_sha256() -> Ptr;
    fn EVP_DigestInit_ex(p: Ptr, md: Ptr, engine: Ptr) -> i32;
    fn EVP_DigestUpdate(p: Ptr, buf: *const u8, len: usize) -> i32;
    fn EVP_DigestFinal_ex(p: Ptr, buf: *mut u8, len: *mut u32) -> i32;
}
pub(crate) struct Digest(Ptr);
impl Drop for Digest {
    fn drop(&mut self) {
        unsafe { EVP_MD_CTX_free(self.0) }
    }
}
impl Digest {
    pub(crate) fn new() -> io::Result<Self> {
        let p = unsafe { EVP_MD_CTX_new() };
        if p.is_null() {
            return Err(error(12));
        }
        let ctx = Self(p);
        if unsafe { EVP_DigestInit_ex(p, EVP_sha256(), std::ptr::null_mut()) } != 1 {
            return Err(error(5));
        }
        Ok(ctx)
    }
    pub(crate) fn update(&mut self, data: &[u8]) -> io::Result<()> {
        if unsafe { EVP_DigestUpdate(self.0, data.as_ptr(), data.len()) } != 1 {
            return Err(error(5));
        }
        Ok(())
    }
    pub(crate) fn finish(self) -> io::Result<String> {
        let mut out = [0; 32];
        let mut len = 0;
        if unsafe { EVP_DigestFinal_ex(self.0, out.as_mut_ptr(), &mut len) } != 1 || len != 32 {
            return Err(error(5));
        }
        Ok(hex(&out))
    }
}
pub(super) fn hex(data: &[u8]) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(data.len() * 2);
    for byte in data {
        write!(out, "{byte:02x}").unwrap();
    }
    out
}
pub(super) fn hash(mut f: File, size: u64, job: Option<&Job>) -> io::Result<String> {
    let mut digest = Digest::new()?;
    let mut buf = vec![0; 256 << 10];
    let mut left = size;
    while left != 0 {
        let n = left.min(buf.len() as u64) as usize;
        f.read_exact(&mut buf[..n])?;
        digest.update(&buf[..n])?;
        if let Some(job) = job {
            advance(job, n as u64)?;
        }
        left -= n as u64;
    }
    digest.finish()
}

fn search(
    job: &Job,
    dir: File,
    path: &str,
    query: &str,
    depth: u8,
    out: &mut String,
) -> io::Result<bool> {
    for ent in fs::read_dir(handle(&dir))? {
        advance(job, 1)?;
        if depth > 48 || job.lock().unwrap().progress > 100_000 {
            return Ok(false);
        }
        let Some(name) = ent?.file_name().into_string().ok().filter(|s| valid(s)) else {
            continue;
        };
        let child = format!("{path}/{name}");
        if child.len() > 4095 {
            continue;
        }
        let f = match open(&dir, &name, PATH) {
            Ok(f) => f,
            Err(e) if matches!(e.raw_os_error(), Some(2 | 13 | 18 | 40)) => continue,
            Err(e) => return Err(e),
        };
        let Ok(stamp) = Stamp::new(&f.metadata()?) else {
            continue;
        };
        if name.to_lowercase().contains(query) {
            if out.len() + child.len() > 31000 {
                return Ok(false);
            }
            out.push_str(&child);
            out.push('\n');
        }
        if stamp.dir && !search(job, f, &child, query, depth + 1, out)? {
            return Ok(false);
        }
    }
    Ok(true)
}
impl Manager {
    pub(super) fn inspect(&mut self, op: u8, src: &str, dst: &str) -> io::Result<()> {
        let (root, p) = self.resolve(src)?;
        let f = open(root, &p, PATH)?;
        let stamp = Stamp::new(&f.metadata()?)?;
        let find = op == 12;
        if stamp.dir != find
            || (find && !valid(dst))
            || (!find && (!dst.is_empty() || stamp.size > 64 << 30))
        {
            return Err(error(BAD_INPUT));
        }
        let path = src.to_owned();
        let query = dst.to_lowercase();
        let job = Arc::new(Mutex::new(State {
            phase: if find { "find" } else { "hash" },
            progress: 0,
            total: if find { 0 } else { stamp.size },
            failure: None,
            result: None,
            cancel: false,
            ..Default::default()
        }));
        let worker = job.clone();
        std::thread::Builder::new().spawn(move || {
            let result = (|| {
                if find {
                    let mut out = String::new();
                    if !search(&worker, f, &path, &query, 0, &mut out)? {
                        out.push_str("[truncated]");
                    }
                    Ok(out)
                } else {
                    let sum = hash(File::open(handle(&f))?, stamp.size, Some(&worker))?;
                    stamp.verify(&f)?;
                    Ok(sum)
                }
            })();
            let mut state = worker.lock().unwrap();
            match result {
                Ok(v) => state.result = Some(v),
                Err(e) => state.failure = Some(code(e)),
            }
            state.phase = "done";
        })?;
        self.job = Some(job);
        Ok(())
    }
}

// O_TMPFILE keeps interrupted writes invisible. linkat publishes the exact
// verified inode without replacing an existing name or following a symlink.
pub(crate) fn anonymous(dir: &File) -> io::Result<File> {
    fs::OpenOptions::new()
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(0o20000000 | DIR)
        .open(handle(dir))
}
pub(crate) fn commit(f: &File, dir: &File, leaf: &CStr) -> io::Result<()> {
    unsafe extern "C" {
        fn linkat(a: i32, p: *const c_char, b: i32, q: *const c_char, flags: i32) -> i32;
    }
    f.sync_all()?;
    let path = CString::new(handle(f)).unwrap();
    check(unsafe { linkat(-100, path.as_ptr(), dir.as_raw_fd(), leaf.as_ptr(), 0x400) })?;
    dir.sync_all()
}
enum Mode {
    Pull(Stamp, Digest),
    Push(File, CString, String),
}
pub(super) struct Wire {
    path: String,
    file: File,
    mode: Mode,
    offset: u64,
    size: u64,
}
const MAX: u64 = 32 << 30;
fn number(s: &str) -> io::Result<u64> {
    s.parse().map_err(|_| error(BAD_INPUT))
}
impl Manager {
    pub(super) fn chunk(&mut self, op: u8, path: &str, cmd: &str) -> io::Result<String> {
        let bad = || error(BAD_INPUT);
        let current = self.wire.take();
        let (root, p) = self.resolve(path)?;
        if cmd == "abort" {
            return Ok("aborted".into());
        }
        if cmd == "start" || cmd.starts_with("start:") {
            let (file, size, mode) = if op == 14 && cmd == "start" {
                let f = open(root, &p, PATH)?;
                let s = Stamp::new(&f.metadata()?)?;
                if s.dir || s.size > MAX {
                    return Err(bad());
                }
                (
                    File::open(handle(&f))?,
                    s.size,
                    Mode::Pull(s, Digest::new()?),
                )
            } else {
                let (len, sha) = cmd
                    .strip_prefix("start:")
                    .and_then(|s| s.split_once(':'))
                    .ok_or_else(bad)?;
                let size = number(len)?;
                if op != 15
                    || size > MAX
                    || sha.len() != 64
                    || !sha.bytes().all(|b| b.is_ascii_hexdigit())
                {
                    return Err(bad());
                }
                let (dir, name) = parent(root, &p)?;
                match open(root, &p, PATH) {
                    Err(e) if e.raw_os_error() == Some(2) => (),
                    Err(e) => return Err(e),
                    Ok(_) => return Err(error(17)),
                }
                space(&dir, size, 1)?;
                (anonymous(&dir)?, size, Mode::Push(dir, name, sha.into()))
            };
            self.wire = Some(Wire {
                path: path.to_owned(),
                file,
                mode,
                size,
                offset: 0,
            });
            return Ok(format!("ready:{size}"));
        }
        let mut w = current.ok_or_else(bad)?;
        if w.path != path || (op == 14) != matches!(w.mode, Mode::Pull(..)) {
            return Err(bad());
        }
        if cmd == "finish" {
            if w.offset != w.size {
                return Err(bad());
            }
            let sum = match w.mode {
                Mode::Pull(s, d) => {
                    s.verify(&w.file)?;
                    d.finish()?
                }
                Mode::Push(dir, name, expected) => {
                    w.file.sync_all()?;
                    w.file.seek(SeekFrom::Start(0))?;
                    let sum = hash(w.file.try_clone()?, w.size, None)?;
                    if sum != expected {
                        return Err(error(74));
                    }
                    commit(&w.file, &dir, &name)?;
                    sum
                }
            };
            return Ok(format!("done:{sum}"));
        }
        let (pos, data) = cmd.split_once(':').ok_or_else(bad)?;
        if number(pos)? != w.offset || w.offset >= w.size {
            return Err(bad());
        }
        let result = match &mut w.mode {
            Mode::Pull(s, d) => {
                if !data.is_empty() {
                    return Err(bad());
                }
                s.verify(&w.file)?;
                let mut buf = vec![0; (w.size - w.offset).min(12000) as usize];
                w.file.read_exact(&mut buf)?;
                d.update(&buf)?;
                w.offset += buf.len() as u64;
                format!("{}:{}", w.offset, hex(&buf))
            }
            Mode::Push(..) => {
                if data.is_empty()
                    || data.len() > 480
                    || data.len() % 2 != 0
                    || !data.is_ascii()
                    || (data.len() / 2) as u64 > w.size - w.offset
                {
                    return Err(bad());
                }
                let bytes = (0..data.len())
                    .step_by(2)
                    .map(|i| u8::from_str_radix(&data[i..i + 2], 16).map_err(|_| bad()))
                    .collect::<io::Result<Vec<_>>>()?;
                w.file.write_all(&bytes)?;
                w.offset += bytes.len() as u64;
                format!("wrote:{}", w.offset)
            }
        };
        self.wire = Some(w);
        Ok(result)
    }
}

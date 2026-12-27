// SPDX-License-Identifier: MIT
#[path = "files_crypto.rs"]
pub(crate) mod crypto;
#[path = "files_exchange.rs"]
pub(crate) mod exchange_tools;
#[path = "files_formats.rs"]
mod formats;
#[path = "files_preview.rs"]
mod preview;
#[path = "files_scan.rs"]
mod scan;
#[path = "files_source.rs"]
mod source;
#[path = "files_tools.rs"]
mod tools;
#[path = "files_zip.rs"]
mod zip;
pub(crate) use source::image_source;
pub(crate) use zip::{gzip,fastboot_fields};
// A short-lived file broker. All filesystem requests run with the authenticated
// user's credentials and no supplementary groups. Neither root is a UI path.
use std::{
    collections::BTreeMap,
    ffi::{c_char, CStr, CString},
    fs::{self, File, Metadata, Permissions},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::fs::{MetadataExt, PermissionsExt},
    },
    sync::{Arc, Mutex},
};
const LIMIT: usize = 256 * 1024;
const STALE: i32 = 116;
const NO_MEDIA: i32 = 123;
const BAD_INPUT: i32 = 22;
#[cfg(target_arch = "aarch64")]
pub(super) const DIR: i32 = 1 << 14;
#[cfg(not(target_arch = "aarch64"))]
pub(super) const DIR: i32 = 1 << 16;
pub(super) const PATH: i32 = 0o10000000;
const CREATE: i32 = 0o301; // O_WRONLY | O_EXCL | O_CREAT

fn error(e: i32) -> io::Error {
    io::Error::from_raw_os_error(e)
}
fn code(e: io::Error) -> i32 {
    e.raw_os_error().unwrap_or(5)
}
pub(super) fn valid(part: &str) -> bool {
    !matches!(part, "" | "." | "..")
        && part.len() <= 255
        && !part.contains(['/', '\\'])
        && !part
            .chars()
            .any(|c| c.is_control() || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
}
fn name(s: &str) -> io::Result<CString> {
    if !valid(s) {
        return Err(error(BAD_INPUT));
    }
    CString::new(s).map_err(|_| error(BAD_INPUT))
}
unsafe extern "C" {
    fn syscall(n: i64, ...) -> i64;
    fn renameat2(a: i32, p: *const i8, b: i32, q: *const i8, flags: u32) -> i32;
    fn unlinkat(dir: i32, p: *const c_char, flags: i32) -> i32;
    fn mkdirat(dir: i32, p: *const c_char, mode: u32) -> i32;
    fn fchown(fd: i32, uid: u32, gid: u32) -> i32;
    fn fstatvfs(fd: i32, buf: *mut u64) -> i32;
}
fn check(n: i32) -> io::Result<()> {
    if n != 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}
// Linux openat2 on x86_64 and arm64. Never fall back to traversal by name.
pub(super) fn open(root: &File, path: &str, flags: i32) -> io::Result<File> {
    if path.is_empty() {
        return root.try_clone();
    }
    if path.len() > 4095 || !path.split('/').all(valid) {
        return Err(error(BAD_INPUT));
    }
    let path = CString::new(path).map_err(|_| error(BAD_INPUT))?;
    let how = [
        (flags | 0o2000000) as u64,
        if flags == CREATE { 0o600 } else { 0 },
        1 | 4 | 8,
    ]; // NO_XDEV | NO_SYMLINKS | BENEATH
    let fd = unsafe {
        syscall(
            437,
            root.as_raw_fd(),
            path.as_ptr(),
            how.as_ptr(),
            std::mem::size_of_val(&how),
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { File::from_raw_fd(fd as i32) })
}
fn handle(f: &File) -> String {
    format!("/proc/self/fd/{}", f.as_raw_fd())
}
fn parent(root: &File, p: &str) -> io::Result<(File, CString)> {
    let (dir, leaf) = p.rsplit_once('/').unwrap_or(("", p));
    Ok((open(root, dir, DIR)?, name(leaf)?))
}
fn mkdir(root: &File, p: &str) -> io::Result<()> {
    let (d, n) = parent(root, p)?;
    check(unsafe { mkdirat(d.as_raw_fd(), n.as_ptr(), 0o700) })?;
    d.sync_all()
}
fn rename(a: &File, p: &CStr, b: &File, q: &CStr) -> io::Result<()> {
    check(unsafe {
        renameat2(
            a.as_raw_fd(),
            p.as_ptr().cast(),
            b.as_raw_fd(),
            q.as_ptr().cast(),
            1,
        )
    })?;
    a.sync_all()?;
    b.sync_all()
}
pub(crate) fn space(root: &File, need: u64, nodes: u64) -> io::Result<u64> {
    // Linux glibc statvfs, both targets use the LP64 ABI.
    let mut v = [0u64; 16];
    check(unsafe { fstatvfs(root.as_raw_fd(), v.as_mut_ptr()) })?;
    let free = v[1].saturating_mul(v[4]);
    if nodes > 0
        && (need
            .saturating_add(nodes.saturating_mul(v[1]))
            .saturating_add(1 << 30)
            > free
            || (v[5] != 0 && nodes + 1024 > v[7]))
    {
        return Err(error(28));
    }
    Ok(free)
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Stamp {
    dev: u64,
    ino: u64,
    size: u64,
    dir: bool,
    changed: (i64, i64),
    modified: (i64, i64),
}
impl Stamp {
    fn new(m: &Metadata) -> io::Result<Self> {
        if !m.is_dir() && (!m.is_file() || m.nlink() != 1) {
            return Err(error(13));
        }
        Ok(Self {
            dev: m.dev(),
            ino: m.ino(),
            size: m.len(),
            dir: m.is_dir(),
            changed: (m.ctime(), m.ctime_nsec()),
            modified: (m.mtime(), m.mtime_nsec()),
        })
    }
    fn verify(self, f: &File) -> io::Result<()> {
        if Self::new(&f.metadata()?)? != self {
            return Err(error(STALE));
        }
        Ok(())
    }
}
type Seen = BTreeMap<String, Stamp>;
struct Manager {
    home: File,
    usb: Option<File>,
    gid: u32,
    seen: Seen,
    job: Option<Job>,
    wire: Option<exchange_tools::Wire>,
}
impl Manager {
    fn new(home: File, usb: Option<File>, gid: u32) -> Self {
        Self {
            home,
            usb,
            gid,
            seen: Seen::new(),
            job: None,
            wire: None,
        }
    }
    fn resolve(&self, path: &str) -> io::Result<(&File, String)> {
        if path.len() > 4095 || !path.split('/').all(valid) {
            return Err(error(BAD_INPUT));
        }
        let (vol, p) = path.split_once('/').unwrap_or((path, ""));
        Ok((
            match vol {
                "home" => &self.home,
                "usb" => self.usb.as_ref().ok_or_else(|| error(NO_MEDIA))?,
                _ => return Err(error(BAD_INPUT)),
            },
            p.into(),
        ))
    }
    fn list(&mut self, path: &str) -> io::Result<String> {
        let (root, p) = self.resolve(path)?;
        let dir = open(root, &p, DIR)?;
        let mut rows = Vec::new();
        let mut size = 0;
        let mut seen = Seen::new();
        if !p.is_empty() {
            seen.insert(path.into(), Stamp::new(&dir.metadata()?)?);
        }
        for entry in fs::read_dir(handle(&dir))? {
            let Some(leaf) = entry?.file_name().into_string().ok().filter(|s| valid(s)) else {
                continue;
            };
            let f = match open(&dir, &leaf, PATH) {
                Ok(f) => f,
                Err(e) if matches!(e.raw_os_error(), Some(40 | 18 | 2)) => continue,
                Err(e) => return Err(e),
            };
            let m = f.metadata()?;
            let Ok(stamp) = Stamp::new(&m) else { continue };
            let row = format!(
                "{}\t{leaf}\t{}\t{:o}\t{}\t{}\t{}\n",
                if stamp.dir { 'D' } else { 'F' },
                m.len(),
                m.mode() & 0o777,
                m.uid(),
                m.gid(),
                m.mtime()
            );
            size += row.len();
            if size >= LIMIT || seen.len().saturating_mul(path.len() + 256) > 4 << 20 {
                return Err(error(75));
            }
            rows.push(row);
            seen.insert(format!("{path}/{leaf}"), stamp);
        }
        if self.seen.len() + seen.len() > 16384 {
            self.seen.clear();
        }
        self.seen
            .retain(|p, _| p.rsplit_once('/').is_none_or(|(d, _)| d != path));
        self.seen.extend(seen);
        rows.sort();
        Ok(rows.concat())
    }
    fn selected(&self, path: &str) -> io::Result<Stamp> {
        let (root, p) = self.resolve(path)?;
        let stamp = *self.seen.get(path).ok_or_else(|| error(STALE))?;
        stamp.verify(&open(root, &p, PATH)?)?;
        Ok(stamp)
    }
    fn execute(&mut self, op: u8, src: &str, dst: &str) -> io::Result<String> {
        // Private read-only query on the user's existing home descriptor.
        if op == SPACE_QUERY && src.is_empty() && dst.is_empty() {
            let mut v = [0u64;16];
            check(unsafe { fstatvfs(self.home.as_raw_fd(),v.as_mut_ptr()) })?;
            return Ok(format!("{} {}", v[1].saturating_mul(v[2]), v[1].saturating_mul(v[4])));
        }
        if let Some(job) = &self.job {
            let mut state = job.lock().map_err(|_| error(5))?;
            if op == 9 {
                if let Some(e) = state.failure {
                    return Err(error(e));
                }
                if let Some(ref result) = state.result {
                    if state.phase == "listed" {
                        return Ok(format!("done\t0\t0\n{result}"));
                    }
                    return Ok(format!("done\n{result}"));
                }
                if state.tasks != 0 {
                    return Ok(format!(
                        "{}\t{}\t{}\t{}\t{}\n{}",
                        if state.paused { "paused" } else { state.phase },
                        state.progress,
                        state.total,
                        state.completed,
                        state.tasks,
                        state.current
                    ));
                }
                return Ok(format!(
                    "{}\t{}\t{}",
                    state.phase, state.progress, state.total
                ));
            }
            if matches!(op, 10 | 23 | 24) {
                if op != 10 && state.tasks == 0 {
                    return Err(error(BAD_INPUT));
                }
                if op == 10 {
                    state.cancel = true;
                }
                state.paused = op == 23 && !state.cancel && state.phase != "done";
                if !state.paused {
                    if let Some(thread) = state.waiter.take() {
                        thread.unpark();
                    }
                }
                return Ok(String::new());
            }
            if !matches!(state.phase, "done" | "listed")
                && state.failure.is_none()
                && !(state.tasks != 0 && matches!(op, 0 | 8 | 16))
            {
                return Err(error(16));
            }
        }
        match op {
            0 => return self.list(src),
            12 | 13 => self.inspect(op, src, dst)?,
            14 | 15 => return self.chunk(op, src, dst),
            16 => return preview::show(self, src, dst),
            17..=21 => self.tool(op, src, dst)?,
            30 if self.wire.is_none() => {
                let (root, path) = self.resolve(dst)?;
                let dir = open(root, &path, DIR)?;
                let mut copies = Vec::new();
                let mut targets = std::collections::BTreeSet::new();
                for src in src.split('\n') {
                    if copies.len() >= 128 || src == dst || dst.starts_with(&format!("{src}/")) {
                        return Err(error(BAD_INPUT));
                    }
                    let (root, path) = self.resolve(src)?;
                    let leaf = name(path.rsplit('/').next().unwrap())?;
                    if !targets.insert(leaf.clone()) {
                        return Err(error(17));
                    }
                    tools::absent(&dir, &leaf)?;
                    copies.push((vec![(root.try_clone()?, path, self.selected(src)?)], leaf));
                }
                self.job = Some(start_queue(copies, dir, false)?);
            }
            25 | 26 if self.wire.is_none() && dst.is_empty() => self.scan(src, op == 26)?,
            27 if self.wire.is_none() && dst.is_empty() => {
                let (f, stamp) = self.source_file(src)?;
                if stamp.size > 64 << 30 {
                    return Err(error(27));
                }
                let job = Arc::new(Mutex::new(State {
                    phase: "hash",
                    total: stamp.size,
                    ..Default::default()
                }));
                let worker = job.clone();
                std::thread::Builder::new().spawn(move || {
                    let result = f
                        .try_clone()
                        .and_then(|fd| exchange_tools::hash(fd, stamp.size, Some(&worker)))
                        .and_then(|sum| stamp.verify(&f).map(|_| sum));
                    let mut state = worker.lock().unwrap();
                    state.phase = "listed";
                    match result {
                        Ok(sum) => {
                            state.result =
                                Some(format!("SHA-256\n{}\n{}\n", &sum[..32], &sum[32..]))
                        }
                        Err(e) => state.failure = Some(code(e)),
                    }
                })?;
                self.job = Some(job);
            }
            1 | 7 => {
                let (target, q) = self.resolve(dst)?;
                if q.is_empty() || op == 7 && !dst.starts_with("usb/") {
                    return Err(error(BAD_INPUT));
                }
                let mut input = Vec::new();
                for path in src.split('\n') {
                    if input.len() >= 512 || op == 7 && !path.starts_with("home/") {
                        return Err(error(BAD_INPUT));
                    }
                    let (root, p) = self.resolve(path)?;
                    let s = self.selected(path)?;
                    if p.is_empty()
                        || op == 1 && (!input.is_empty() || dst.starts_with(&format!("{path}/")))
                    {
                        return Err(error(BAD_INPUT));
                    }
                    input.push((root.try_clone()?, p, s));
                }
                let (dir, leaf) = parent(target, &q)?;
                self.job = Some(start(input, dir, leaf, op == 7)?);
            }
            2 | 3 | 5 | 6 => {
                let (root, p) = self.resolve(src)?;
                let (dir, leaf) = parent(root, &p)?;
                let stamp = self.selected(src)?;
                let f = open(&dir, leaf.to_str().unwrap(), PATH)?;
                stamp.verify(&f)?;
                match op {
                    2 => {
                        let (other, q) = self.resolve(dst)?;
                        if !std::ptr::eq(root, other) {
                            return Err(error(18));
                        }
                        let (b, end) = parent(other, &q)?;
                        rename(&dir, &leaf, &b, &end)?;
                    }
                    3 => {
                        check(unsafe {
                            unlinkat(
                                dir.as_raw_fd(),
                                leaf.as_ptr(),
                                if stamp.dir { 0x200 } else { 0 },
                            )
                        })?;
                        dir.sync_all()?;
                    }
                    5 => {
                        if dst.len() != 3 || !dst.bytes().all(|c| matches!(c, b'0'..=b'7')) {
                            return Err(error(BAD_INPUT));
                        }
                        fs::set_permissions(
                            handle(&f),
                            Permissions::from_mode(
                                u32::from_str_radix(dst, 8).map_err(|_| error(BAD_INPUT))?,
                            ),
                        )?;
                    }
                    _ => {
                        let fd = File::open(handle(&f))?;
                        check(unsafe { fchown(fd.as_raw_fd(), u32::MAX, self.gid) })?;
                    }
                }
                self.seen.remove(src);
            }
            4 => {
                let (d, p) = self.resolve(src)?;
                space(d, 0, 1)?;
                mkdir(d, &p)?;
            }
            8 => return Ok(space(self.resolve(src)?.0, 0, 0)?.to_string()),
            11 => {
                if !dst.starts_with("usb/")
                    || src.is_empty()
                    || src.len() > 16384
                    || src
                        .chars()
                        .any(|c| c.is_control() && !matches!(c, '\n' | '\t'))
                {
                    return Err(error(BAD_INPUT));
                }
                let (root, p) = self.resolve(dst)?;
                space(root, src.len() as u64, 1)?;
                let mut dest = open(root, &p, CREATE)?;
                dest.write_all(src.as_bytes())?;
                dest.sync_all()?;
                parent(root, &p)?.0.sync_all()?;
            }
            _ => return Err(error(BAD_INPUT)),
        }
        Ok(String::new())
    }
}

#[derive(Default)]
struct State {
    paused: bool,
    waiter: Option<std::thread::Thread>,
    current: String,
    completed: usize,
    tasks: usize,
    phase: &'static str,
    progress: u64,
    total: u64,
    failure: Option<i32>,
    result: Option<String>,
    cancel: bool,
}
type Job = Arc<Mutex<State>>;
fn advance(job: &Job, n: u64) -> io::Result<()> {
    let mut s = job.lock().map_err(|_| error(5))?;
    while s.paused && !s.cancel {
        s.waiter = Some(std::thread::current());
        drop(s);
        std::thread::park();
        s = job.lock().map_err(|_| error(5))?;
    }
    if s.cancel {
        return Err(error(125));
    }
    s.progress += n;
    Ok(())
}
type Input = (File, String, Stamp);
struct Entry {
    index: usize,
    path: String,
    output: String,
    stamp: Stamp,
}
#[derive(Default)]
struct Plan {
    entries: Vec<Entry>,
    bytes: u64,
    memory: usize,
}
impl Plan {
    fn add(&mut self, job: &Job, root: &File, e: Entry, depth: usize) -> io::Result<()> {
        advance(job, 0)?;
        self.memory += e.path.len() + e.output.len() + 128;
        if depth > 64 || self.memory > 16 << 20 || self.entries.len() >= 50_000 {
            return Err(error(75));
        }
        let f = open(root, &e.path, PATH)?;
        e.stamp.verify(&f)?;
        if !e.stamp.dir {
            self.bytes = self
                .bytes
                .checked_add(e.stamp.size)
                .ok_or_else(|| error(75))?;
            self.entries.push(e);
            return Ok(());
        }
        let (index, p, q) = (e.index, e.path.clone(), e.output.clone());
        self.entries.push(e);
        for item in fs::read_dir(handle(&f))? {
            let leaf = item?
                .file_name()
                .into_string()
                .map_err(|_| error(BAD_INPUT))?;
            if !valid(&leaf) {
                return Err(error(BAD_INPUT));
            }
            let stamp = Stamp::new(&open(&f, &leaf, PATH)?.metadata()?)?;
            self.add(
                job,
                root,
                Entry {
                    index,
                    path: format!("{p}/{leaf}"),
                    output: format!("{q}/{leaf}"),
                    stamp,
                },
                depth + 1,
            )?;
        }
        Ok(())
    }
}
fn transfer(
    job: &Job,
    input: Vec<Input>,
    dest: File,
    leaf: CString,
    backup: bool,
) -> io::Result<()> {
    let mut plan = Plan::default();
    let partial = format!(".{}.partial", leaf.to_str().unwrap());
    let tmp = name(&partial)?;
    for (index, (root, p, stamp)) in input.iter().enumerate() {
        let output = if backup {
            format!("{partial}/{}", p.rsplit('/').next().unwrap())
        } else {
            partial.clone()
        };
        plan.add(
            job,
            root,
            Entry {
                index,
                path: p.clone(),
                output,
                stamp: *stamp,
            },
            0,
        )?;
    }
    space(&dest, plan.bytes, plan.entries.len() as u64 + 1)?;
    match open(&dest, leaf.to_str().unwrap(), PATH) {
        Ok(_) => return Err(error(17)),
        Err(e) if e.raw_os_error() == Some(2) => (),
        Err(e) => return Err(e),
    }
    job.lock().unwrap().total = plan.bytes;
    if backup {
        mkdir(&dest, &partial)?;
    }
    let mut buf = vec![0u8; 256 << 10];
    let mut check_buf = vec![0u8; buf.len()];
    // Publish the new name only after rereading both trees and comparing
    // every byte. Partial output is distinguishable even after a power loss.
    for verify in [false, true] {
        if verify {
            let mut s = job.lock().unwrap();
            s.progress = 0;
            s.phase = "verify";
        }
        for e in &plan.entries {
            advance(job, 0)?;
            let f = open(&input[e.index].0, &e.path, PATH)?;
            e.stamp.verify(&f)?;
            if e.stamp.dir {
                if verify {
                    open(&dest, &e.output, DIR)?;
                } else {
                    mkdir(&dest, &e.output)?;
                }
                continue;
            }
            let mut source = File::open(handle(&f))?;
            let mut target = if verify {
                let h = open(&dest, &e.output, PATH)?;
                let m = Stamp::new(&h.metadata()?)?;
                if m.dir || m.size != e.stamp.size {
                    return Err(error(74));
                }
                File::open(handle(&h))?
            } else {
                open(&dest, &e.output, CREATE)?
            };
            let mut left = e.stamp.size;
            while left != 0 {
                let n = left.min(buf.len() as u64) as usize;
                source.read_exact(&mut buf[..n])?;
                if verify {
                    target.read_exact(&mut check_buf[..n])?;
                    if buf[..n] != check_buf[..n] {
                        return Err(error(74));
                    }
                } else {
                    target.write_all(&buf[..n])?;
                }
                advance(job, n as u64)?;
                left -= n as u64;
            }
            e.stamp.verify(&source)?;
            if !verify {
                target.sync_all()?;
                parent(&dest, &e.output)?.0.sync_all()?;
            }
        }
    }
    advance(job, 0)?;
    rename(&dest, &tmp, &dest, &leaf)
}
fn start(input: Vec<Input>, dest: File, leaf: CString, backup: bool) -> io::Result<Job> {
    start_queue(vec![(input, leaf)], dest, backup)
}
fn start_queue(copies: Vec<(Vec<Input>, CString)>, dest: File, backup: bool) -> io::Result<Job> {
    let job = Arc::new(Mutex::new(State {
        phase: "copy",
        tasks: if backup { 0 } else { copies.len() },
        ..Default::default()
    }));
    let worker = job.clone();
    std::thread::Builder::new().spawn(move || {
        // Lower this copy thread only. UI and thermal handling retain priority.
        unsafe extern "C" {
            fn nice(incr: i32) -> i32;
        }
        unsafe {
            nice(5);
        }
        let result = copies.into_iter().try_for_each(|(input, leaf)| {
            {
                let mut s = worker.lock().unwrap();
                s.phase = "copy";
                s.current = leaf.to_string_lossy().into_owned();
                s.progress = 0;
                s.total = 0;
            }
            transfer(&worker, input, dest.try_clone()?, leaf, backup)?;
            worker.lock().unwrap().completed += 1;
            Ok::<(), io::Error>(())
        });
        let mut s = worker.lock().unwrap();
        s.paused = false;
        s.failure = result.err().map(code);
        s.phase = "done";
    })?;
    Ok(job)
}

use crate::{fedora::Identity, Backend};
use std::{os::unix::net::UnixStream, path::Path, time::Duration};
fn packet(stream: &mut UnixStream) -> io::Result<String> {
    let mut len = [0; 4];
    stream.read_exact(&mut len)?;
    let n = u32::from_le_bytes(len) as usize;
    if n > LIMIT {
        return Err(error(75));
    }
    let mut text = vec![0; n];
    stream.read_exact(&mut text)?;
    String::from_utf8(text).map_err(|_| error(BAD_INPUT))
}
fn send(stream: &mut UnixStream, bytes: &[u8]) -> io::Result<()> {
    stream.write_all(&(bytes.len() as u32).to_le_bytes())?;
    stream.write_all(bytes)
}
pub fn alive(stream: &UnixStream) -> bool {
    unsafe extern "C" {
        fn recv(fd: i32, buf: *mut u8, len: usize, flags: i32) -> isize;
    }
    let mut b = 0;
    unsafe {
        recv(stream.as_raw_fd(), &mut b, 1, 2 | 64) < 0
            && io::Error::last_os_error().kind() == io::ErrorKind::WouldBlock
    }
}
const SPACE_QUERY: u8 = 241;
#[test]
fn space_query_only_accepts_consistent_replies() {
    for (reply, expected) in [("120 70",Some((120,70))),("0 0",None),("120 121",None),("invalid",None)] {
        let (client,mut peer)=UnixStream::pair().unwrap();
        let server=std::thread::spawn(move || {
            let mut op=[0];
            peer.read_exact(&mut op).unwrap();
            assert_eq!(op,[SPACE_QUERY]);
            assert!(packet(&mut peer).unwrap().is_empty());
            assert!(packet(&mut peer).unwrap().is_empty());
            peer.write_all(&[0;4]).unwrap();
            send(&mut peer,reply.as_bytes()).unwrap();
        });
        assert_eq!(volume_space(&mut crate::fedora::Link(client)),expected);
        server.join().unwrap();
    }
}
pub(super) fn volume_space(link: &mut crate::fedora::Link) -> Option<(u64,u64)> {
    if !alive(&link.0) {return None;}
    let (code,text)=exchange(&mut link.0,SPACE_QUERY,"","").ok()?;
    let (total,free)=text.split_once(' ')?;
    let (total,free)=(total.parse::<u64>().ok()?,free.parse::<u64>().ok()?);
    (code==0 && total>0 && free<=total).then_some((total,free))
}
fn exchange(stream: &mut UnixStream, op: u8, src: &str, dst: &str) -> io::Result<(i32, String)> {
    stream.write_all(&[op])?;
    send(stream, src.as_bytes())?;
    send(stream, dst.as_bytes())?;
    let mut errno = [0; 4];
    stream.read_exact(&mut errno)?;
    Ok((i32::from_le_bytes(errno), packet(stream)?))
}
#[no_mangle]
extern "C" fn files(
    b: &mut Backend,
    op: i32,
    src: *const c_char,
    dst: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    if !out.is_null() && cap > 0 {
        unsafe {
            *out = 0;
        }
    }
    let concurrent = b.network_active && b.network_files.is_some() && !b.guest_active;
    if !concurrent && b.authorized.is_none() {
        return 13;
    };
    if !matches!(op,0..=21|23..=27|30) || !b.touched || (b.sharing && !concurrent) {
        return 13;
    }
    if op >= 16
        && (concurrent
            || b.guest_active
            || b.layout_frozen
            || (!b.file_rw && matches!(op, 17 | 18 | 20 | 21 | 30)))
    {
        return 13;
    }
    let read = |p: *const c_char| {
        if p.is_null() {
            Some("")
        } else {
            unsafe { CStr::from_ptr(p) }
                .to_str()
                .ok()
                .filter(|s| s.len() <= LIMIT)
        }
    };
    let (Some(a), Some(c)) = (read(src), read(dst)) else {
        return BAD_INPUT;
    };
    if op == 15
        && (c.starts_with("start:") || c == "finish")
        && (crate::battery() < 40
            || crate::read("/sys/class/power_supply/qcom-battmgr-bat/health") != "Good")
    {
        return 11;
    }
    if b.file_rw
        && !b.file_usb
        && (a == "usb" || a.starts_with("usb/") || c.starts_with("usb/") || op == 30 && c == "usb")
    {
        if !attach(b) {
            return NO_MEDIA;
        }
    }
    let channel = if concurrent {
        &mut b.network_files
    } else {
        &mut b.authorized
    };
    let Some(link) = channel.as_mut() else {
        return 13;
    };
    let Ok((errno, text)) = exchange(&mut link.0, op as u8, a, c) else {
        *channel = None;
        return 5;
    };
    if !text.is_empty() {
        if out.is_null() || cap <= text.len() {
            return 75;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(text.as_ptr(), out.cast(), text.len());
            *out.add(text.len()) = 0;
        }
    }
    errno
}

pub fn session(mut socket: UnixStream, id: Identity) -> io::Result<()> {
    unsafe extern "C" {
        fn setgroups(n: usize, p: *const u32) -> i32;
        fn setuid(uid: u32) -> i32;
        fn setgid(gid: u32) -> i32;
    }
    // Never drop the UID in the privileged display process.
    unsafe {
        check(setgroups(0, std::ptr::null()))?;
        check(setgid(id.gid))?;
        check(setuid(id.uid))?;
        check(crate::prctl(4, 0usize, 0usize, 0usize, 0usize))?;
    }
    let home = File::open(id.home.to_str().map_err(|_| error(13))?)?;
    if home.metadata()?.uid() != id.uid || !home.metadata()?.is_dir() {
        return Err(error(13));
    }
    let mut m = Manager::new(home, None, id.gid);
    socket.set_write_timeout(Some(Duration::from_secs(5)))?;
    socket.set_read_timeout(Some(Duration::from_secs(600)))?;
    socket.write_all(&[0])?;
    loop {
        let mut op = [0];
        if socket.read(&mut op)? == 0 {
            return Ok(());
        }
        let src = packet(&mut socket)?;
        let mut dst = packet(&mut socket)?;
        if m.usb.is_none()
            && (src.starts_with("usb") || dst.starts_with("usb/") || op[0] == 30 && dst == "usb")
        {
            m.usb = external();
        }
        if op[0] == source::OPEN {
            source::serve(&mut socket, &m, &src)?;
            continue;
        }
        let response = m.execute(op[0], &src, &dst);
        if matches!(op[0], 17 | 18) {
            crypto::wipe(unsafe { dst.as_bytes_mut() });
        }
        let (errno, text) = match response {
            Ok(t) => (0, t),
            Err(e) => (code(e), String::new()),
        };
        socket.write_all(&errno.to_le_bytes())?;
        send(&mut socket, text.as_bytes())?;
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    include!("files_tests.rs");
    struct Fixture(std::path::PathBuf);
    impl Fixture {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("uke-files-{}-{name}", std::process::id()));
            fs::create_dir(&dir).unwrap();
            for sub in ["home", "usb", "home/Documents"] {
                fs::create_dir(dir.join(sub)).unwrap();
            }
            fs::write(dir.join("home/Documents/a"), b"fixture").unwrap();
            Self(dir)
        }
        fn manager(&self) -> Manager {
            Manager::new(
                File::open(self.0.join("home")).unwrap(),
                Some(File::open(self.0.join("usb")).unwrap()),
                self.0.metadata().unwrap().gid(),
            )
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }
    #[test]
    fn confined_edits() {
        let fixture = Fixture::new("edit");
        let mut m = fixture.manager();
        let dir = fixture.0.join("home");
        symlink("../usb", dir.join("link")).unwrap();
        fs::write(dir.join("hard"), "test").unwrap();
        fs::hard_link(dir.join("hard"), dir.join("alias")).unwrap();
        let list = m.execute(0, "home", "").unwrap();
        assert!(list.starts_with("D\tDocuments\t") && list.lines().count() == 1);
        for p in [
            "/etc",
            "home/..",
            "home//a",
            "home/link",
            "home/../usb",
            "home/a\n",
            "home/.",
        ] {
            assert!(m.execute(0, p, "").is_err());
        }
        assert!(m.execute(3, "home/hard", "").is_err());
        assert!(m.execute(4, "home/link/new", "").is_err());
        m.execute(4, "home/sub", "").unwrap();
        let p = "home/Documents/a";
        assert!(m.execute(3, p, "").is_err());
        m.execute(0, "home/Documents", "").unwrap();
        assert!(m.execute(5, p, "4755").is_err());
        m.execute(5, p, "640").unwrap();
        assert_eq!(
            dir.join("Documents/a").metadata().unwrap().mode() & 0o777,
            0o640
        );
        m.execute(0, "home/Documents", "").unwrap();
        m.execute(6, p, "").unwrap();
        m.execute(0, "home/Documents", "").unwrap();
        m.execute(2, p, "home/sub/b").unwrap();
        assert!(m.execute(3, p, "").is_err());
        m.execute(0, "home/sub", "").unwrap();
        fs::write(dir.join("sub/b"), "new contents").unwrap();
        assert!(m.execute(3, "home/sub/b", "").is_err());
        m.execute(0, "home/sub", "").unwrap();
        m.execute(3, "home/sub/b", "").unwrap();
        assert!(!dir.join("sub/b").exists());
    }

    fn finish(m: &mut Manager) -> io::Result<String> {
        for _ in 0..1000 {
            let p = m.execute(9, "", "")?;
            if p.starts_with("done") {
                return Ok(p);
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("copy did not terminate");
    }
    #[test]
    fn verified_copy_and_backup() {
        let fixture = Fixture::new("backup");
        let mut m = fixture.manager();
        m.execute(0, "home", "").unwrap();
        m.execute(0, "home/Documents", "").unwrap();
        m.execute(7, "home/Documents", "usb/session").unwrap();
        assert_eq!(finish(&mut m).unwrap(), "done\t7\t7");
        assert_eq!(
            fs::read(fixture.0.join("usb/session/Documents/a")).unwrap(),
            b"fixture"
        );
        m.execute(1, "home/Documents/a", "home/copy").unwrap();
        finish(&mut m).unwrap();
        assert_eq!(fs::read(fixture.0.join("home/copy")).unwrap(), b"fixture");
        m.execute(1, "home/Documents/a", "home/copy")
            .and_then(|_| finish(&mut m))
            .unwrap_err();
        m.execute(11, "Clean report\n", "usb/report").unwrap();
        assert!(m.execute(11, "overwrite", "usb/report").is_err());
        m.usb = None;
        assert!(m.execute(8, "usb", "").is_err());
        assert!(m.execute(7, "home/Documents", "usb/other").is_err());
    }
    #[test]
    fn search_hash_and_wire() {
        let fixture = Fixture::new("wire");
        let mut m = fixture.manager();
        let src = "home/Documents/a";
        let target = "home/new";
        let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        fs::write(fixture.0.join("home/Documents/a"), b"abc").unwrap();
        symlink("/etc", fixture.0.join("home/bad")).unwrap();
        m.execute(12, "home", "A").unwrap();
        assert_eq!(finish(&mut m).unwrap(), "done\nhome/Documents/a\n");
        m.execute(13, src, "").unwrap();
        assert_eq!(finish(&mut m).unwrap(), format!("done\n{sha}"));
        assert!(m.execute(14, "home/bad/passwd", "start").is_err());
        assert_eq!(m.execute(14, src, "start").unwrap(), "ready:3");
        assert_eq!(m.execute(14, src, "0:").unwrap(), "3:616263");
        assert_eq!(m.execute(14, src, "finish").unwrap(), format!("done:{sha}"));
        let start = format!("start:3:{sha}");
        m.execute(15, target, &start).unwrap();
        assert!(m.execute(15, target, "1:6122").is_err());
        m.execute(15, target, &start).unwrap();
        m.execute(15, target, "0:616264").unwrap();
        assert!(m.execute(15, target, "finish").is_err());
        assert!(!fixture.0.join("home/new").exists());
        m.execute(15, target, &start).unwrap();
        m.execute(15, target, "0:616263").unwrap();
        m.execute(15, target, "finish").unwrap();
        assert_eq!(fs::read(fixture.0.join("home/new")).unwrap(), b"abc");
        assert!(m.execute(15, target, &start).is_err());
    }
    #[test]
    fn cancelled_and_unsafe_backups_stay_unpublished() {
        let fixture = Fixture::new("cancel");
        let dir = &fixture.0;
        let mut m = fixture.manager();
        File::create(dir.join("home/Documents/b"))
            .unwrap()
            .set_len(4 << 20)
            .unwrap();
        m.execute(0, "home", "").unwrap();
        m.execute(7, "home/Documents", "usb/cancel").unwrap();
        m.execute(10, "", "").unwrap();
        assert_eq!(finish(&mut m).unwrap_err().raw_os_error(), Some(125));
        assert!(!dir.join("usb/cancel").exists());
        symlink("/etc", dir.join("home/Documents/escape")).unwrap();
        m.execute(0, "home", "").unwrap();
        m.execute(7, "home/Documents", "usb/unsafe").unwrap();
        assert!(finish(&mut m).is_err());
        assert!(!dir.join("usb/unsafe").exists());
        assert!(dir.join("home/Documents/a").exists());
    }
}

pub fn offline(b: &mut Backend, user: &str, inspect: bool) -> i32 {
    use std::os::fd::OwnedFd;
    use std::process::{Command, Stdio};
    if std::process::id() != 1 {
        return 95;
    }
    let Ok((mut sock, other)) = UnixStream::pair() else {
        return 4;
    };
    if sock.set_read_timeout(Some(Duration::from_secs(8))).is_err() {
        return 4;
    }
    let Ok(child) = Command::new("/init")
        .env_clear()
        .args([
            if inspect {
                "--offline-chroot"
            } else {
                "--offline-files"
            },
            user,
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .stdin(Stdio::from(OwnedFd::from(other)))
        .spawn()
    else {
        return 4;
    };
    b.offline_child = Some(child);
    let mut ok = [1];
    if sock.read_exact(&mut ok).is_err() || ok[0] != 0 {
        b.logout();
        return 4;
    }
    if inspect {
        b.link = Some(crate::fedora::Link(sock));
        b.sharing = true;
    } else {
        b.authorized = Some(crate::fedora::Link(sock));
        b.file_user = Some(user.to_owned());
    }
    0
}
pub fn offline_session(user: &str, inspect: bool) -> io::Result<()> {
    if fs::read_link("/proc/1/exe")? != Path::new("/init")
        || std::env::current_exe()? != Path::new("/init")
    {
        return Err(error(13));
    }
    let id = crate::fedora::account_at(user, Path::new(crate::ROOT))?;
    let socket = unsafe { UnixStream::from_raw_fd(0) };
    if inspect {
        crate::console::inspect(socket, id, true)
    } else {
        session(socket, id)
    }
}

#[test]
fn file_session_requires_live_authenticated_channel() {
    use crate::{action, fedora::Link, status};
    use std::ptr::{null, null_mut};
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut b = Backend {
        link: Some(Link(client)),
        ..Default::default()
    };
    let request = |b: &mut Backend| action(b, 58, c"admin".as_ptr(), c"test".as_ptr());
    assert_eq!(request(&mut b), 9);
    assert_eq!(status(&mut b, 12), 0);
    assert_eq!(action(&mut b, 50, null(), null()), 0);
    assert_eq!(request(&mut b), 1);
    b.authorized = b.link.take();
    assert_eq!(status(&mut b, 12), 1);
    assert_eq!(status(&mut b, 8), -1);
    assert_eq!(action(&mut b, 53, null(), null()), 0);
    assert_eq!(status(&mut b, 12), 0);
    assert_eq!(
        files(&mut b, 0, c"home".as_ptr(), null(), null_mut(), 0),
        13
    );
    assert_eq!(server.read(&mut [0u8; 1]).unwrap(), 0);
    let (client, server) = UnixStream::pair().unwrap();
    b.authorized = Some(Link(client));
    drop(server);
    assert_eq!(status(&mut b, 12), 0);
    assert!(b.authorized.is_none());
}

// The first login only opens a read-only inspection handle. Opening the file
// manager consumes that handle. A new worker drops privileges after replay.
pub(super) fn mode(b: &mut Backend, write: bool) -> i32 {
    if std::process::id() != 1
        || !b.touched
        || b.sharing
        || !b.authenticated()
        || b.layout_frozen
        || b.provision_media
    {
        return 13;
    }
    if b.file_rw == write {
        return 0;
    }
    let (Some(user), Some(dev)) = (b.file_user.clone(), b.device.clone()) else {
        return 13;
    };
    if crate::partition().as_ref() != Some(&dev) {
        return 13;
    }
    if write && (!crate::repair::local_allowed() || !crate::repair::correct_root(&dev)) {
        return 13;
    }
    b.close_files();
    if b.layout_frozen {
        return 13;
    }
    if write {
        if unsafe { crate::umount(c"/system".as_ptr()) } != 0 {
            return 16;
        }
        if !crate::volume::mount(&dev, 14) {
            if !crate::installed(&dev) {
                b.layout_frozen = true;
                b.device = None;
            }
            return 30;
        }
        b.file_rw = true;
    }
    if !crate::auth::admins(Path::new(crate::ROOT), None).is_some_and(|list| list.contains(&user))
        || offline(b, &user, false) != 0
    {
        b.close_files();
        return 13;
    }
    0
}

pub(super) fn release(b: &mut Backend) {
    if b.file_usb {
        if unsafe { crate::umount(c"/usb".as_ptr()) } != 0 {
            b.layout_frozen = true;
        }
        b.file_usb = false;
    }
    if b.file_rw {
        b.file_rw = false;
        if unsafe { crate::umount(c"/system".as_ptr()) } != 0
            || b.device != crate::partition()
            || !b.device.as_deref().is_some_and(crate::installed)
        {
            b.layout_frozen = true;
            b.device = None;
            b.users.clear();
        }
    }
}
fn attach(b: &mut Backend) -> bool {
    if !b.touched || !b.file_rw || std::process::id() != 1 || !crate::fedora::permission() {
        return false;
    }
    let Some(id) = b
        .file_user
        .as_deref()
        .and_then(|s| crate::fedora::account_at(s, Path::new(crate::ROOT)).ok())
    else {
        return false;
    };
    let Some(dev) = crate::reset::media().filter(|dev| crate::repair::external_device(dev)) else {
        return false;
    };
    let opts = format!("uid={},gid={},umask=0077", id.uid, id.gid);
    b.file_usb = ["exfat", "vfat", "ext4"].iter().any(|kind| {
        crate::mount_fs(
            &dev,
            "/usb",
            kind,
            14,
            if *kind == "ext4" { "" } else { &opts },
        )
    });
    b.file_usb
}
// Match the open mount handle rather than exposing the empty RAM directory.
fn external() -> Option<File> {
    let dir = File::open("/usb").ok()?;
    let info = fs::read_to_string(format!("/proc/self/fdinfo/{}", dir.as_raw_fd())).ok()?;
    let id = info.lines().find_map(|s| s.strip_prefix("mnt_id:"))?.trim();
    let mounts = fs::read_to_string("/proc/self/mountinfo").ok()?;
    let row = mounts
        .lines()
        .find(|s| s.split_whitespace().next() == Some(id))?;
    let f: Vec<_> = row.split_ascii_whitespace().collect();
    if f.get(3..5) != Some(&["/", "/usb"][..])
        || !["nodev", "nosuid", "noexec"]
            .iter()
            .all(|flag| f[5].split(',').any(|s| s == *flag))
    {
        return None;
    }
    let dev = Path::new("/sys/dev/block").join(f[2]).canonicalize().ok()?;
    if dev.parent() == Some(Path::new("/sys/devices/virtual/block"))
        && dev
            .file_name()?
            .to_str()?
            .strip_prefix("loop")?
            .parse::<u32>()
            .is_ok()
        && f[5].split(',').any(|flag| flag == "ro")
        && fs::read_to_string(dev.join("ro")).ok()?.trim() == "1"
        && row
            .split_once(" - ")
            .is_some_and(|(_, fs)| fs.starts_with("ext4 ") || fs.starts_with("squashfs "))
    {
        return Some(dir);
    }
    dev.ancestors()
        .any(|p| {
            p.join("subsystem")
                .canonicalize()
                .is_ok_and(|s| s == Path::new("/sys/bus/usb"))
        })
        .then_some(dir)
}
#[test]
fn standalone_files_need_live_login() {
    let mut b = Backend::default();
    for write in [true, false] {
        assert_ne!(mode(&mut b, write), 0);
    }
    assert!(!attach(&mut b));
    assert!(!b.file_rw && !b.file_usb);
}

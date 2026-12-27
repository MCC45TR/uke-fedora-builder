// SPDX-License-Identifier: MIT
//! Shared admission, async progress and exclusive output handling.
use super::*;

pub(super) fn absent(dir: &File, leaf: &CStr) -> io::Result<()> {
    match open(dir, leaf.to_str().unwrap(), PATH) {
        Ok(_) => Err(error(17)),
        Err(e) if e.raw_os_error() == Some(2) => Ok(()),
        Err(e) => Err(e),
    }
}

pub(super) fn temporary() -> io::Result<String> {
    let mut random = [0u8; 16];
    crypto::random(&mut random)?;
    Ok(format!(".uke-{:032x}.partial", u128::from_le_bytes(random)))
}

// An unnamed inode is preferable. FAT, exFAT and some other filesystems
// require a private staging name. Never truncate or replace a destination.
pub(super) fn publish(
    job: &Job,
    dir: &File,
    leaf: &CStr,
    write: impl FnOnce(&mut File) -> io::Result<()>,
) -> io::Result<()> {
    absent(dir, leaf)?;
    advance(job, 0)?;
    match exchange_tools::anonymous(dir) {
        Ok(mut out) => {
            write(&mut out)?;
            advance(job, 0)?;
            exchange_tools::commit(&out, dir, leaf)
        }
        Err(e) if matches!(e.raw_os_error(), Some(95 | 22 | 21)) => {
            let staged = temporary()?;
            let tmp = name(&staged)?;
            let mut out = open(dir, &staged, CREATE)?;
            let ours = |out: &File| {
                let Ok(meta) = out.metadata() else {
                    return false;
                };
                let Ok(t) = open(dir, &staged, PATH).and_then(|f| f.metadata()) else {
                    return false;
                };
                t.dev() == meta.dev() && t.ino() == meta.ino() && t.nlink() == 1
            };
            let result = (|| {
                write(&mut out)?;
                out.sync_all()?;
                advance(job, 0)?;
                Ok::<(), io::Error>(())
            })();
            if !ours(&out) {
                return Err(error(STALE));
            }
            let result = result.and_then(|_| rename(dir, &tmp, dir, leaf));
            if result.is_err() && ours(&out) {
                unsafe {
                    unlinkat(dir.as_raw_fd(), tmp.as_ptr(), 0);
                }
            }
            result
        }
        Err(e) => Err(e),
    }
}

impl Manager {
    pub(super) fn tool(&mut self, op: u8, src: &str, dst: &str) -> io::Result<()> {
        if self.wire.is_some() {
            return Err(error(16));
        }
        let (dest, secret) = if matches!(op, 17 | 18) {
            let (path, password) = dst.split_once('\n').ok_or_else(|| error(BAD_INPUT))?;
            if !(8..=1024).contains(&password.len()) || password.chars().any(char::is_control) {
                return Err(error(BAD_INPUT));
            }
            (path, crypto::Secret(password.as_bytes().to_vec()))
        } else {
            (dst, crypto::Secret(Vec::new()))
        };
        let stamp = self.selected(src)?;
        let (root, p) = self.resolve(src)?;
        if p.is_empty() || (stamp.dir && (op != 21 || dest.starts_with(&format!("{src}/")))) {
            return Err(error(BAD_INPUT));
        }
        let (dir, leaf) = if op == 19 {
            if !dest.is_empty() {
                return Err(error(BAD_INPUT));
            }
            (root.try_clone()?, name("unused")?)
        } else {
            let (output, path) = self.resolve(dest)?;
            let (dir, leaf) = parent(output, &path)?;
            absent(&dir, &leaf)?;
            (dir, leaf)
        };
        let source = if op == 21 {
            root.try_clone()?
        } else {
            self.source_file(src)?.0
        };
        let job = Arc::new(Mutex::new(State {
            phase: match op {
                17 => "encrypt",
                18 => "decrypt",
                19 => "archive",
                20 => "extract",
                _ => "compress",
            },
            progress: 0,
            total: 0,
            failure: None,
            result: None,
            cancel: false,
            ..Default::default()
        }));
        let worker = job.clone();
        std::thread::Builder::new().spawn(move || {
            unsafe extern "C" {
                fn nice(incr: i32) -> i32;
            }
            unsafe {
                nice(5);
            }
            let result = match op {
                17 | 18 => {
                    crypto::run(&worker, source, stamp, &dir, &leaf, secret, op == 17).map(|_| None)
                }
                19 | 20 => zip::read(&worker, source, stamp, &dir, &leaf, op == 20),
                _ => zip::create(&worker, source, p, stamp, &dir, &leaf).map(|_| None),
            };
            let mut state = worker.lock().unwrap();
            state.phase = "done";
            match result {
                Ok(Some(lines)) => {
                    state.result = Some(lines);
                    state.phase = "listed";
                }
                Ok(None) => (),
                Err(e) => state.failure = Some(code(e)),
            }
        })?;
        self.job = Some(job);
        Ok(())
    }
}

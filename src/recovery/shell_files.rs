// SPDX-License-Identifier: MIT
use super::*;
use std::{
    ffi::CString,
    os::{fd::AsRawFd, unix::fs::PermissionsExt},
};

pub(super) fn flags(args: &mut &[&str], allowed: &str) -> Result<String> {
    let mut flags = String::new();
    while let Some((&s, rest)) = args.split_first() {
        if !s.starts_with('-') || s == "-" {
            break;
        }
        *args = rest;
        if s == "--" {
            break;
        }
        check(s[1..].chars().all(|c| allowed.contains(c)))?;
        flags.push_str(&s[1..]);
    }
    Ok(flags)
}
fn glob(pattern: &str, name: &str) -> Result<bool> {
    unsafe extern "C" {
        fn fnmatch(pattern: *const std::ffi::c_char, s: *const std::ffi::c_char, flags: i32)
            -> i32;
    }
    let pattern = CString::new(pattern).map_err(|_| bad())?;
    let name = CString::new(name).map_err(|_| bad())?;
    Ok(unsafe { fnmatch(pattern.as_ptr(), name.as_ptr(), 0) } == 0)
}
fn size(bytes: u64, human: bool) -> String {
    if !human || bytes < 1024 {
        return bytes.to_string();
    }
    let mut result = bytes as f64;
    for unit in ["K", "M", "G", "T", "P", "E"] {
        result /= 1024.;
        if result < 1024. {
            return format!("{result:.1}{unit}");
        }
    }
    bytes.to_string()
}
fn size_matches(spec: &str, n: u64) -> Result<bool> {
    let amount = spec.strip_prefix(['+', '-']).unwrap_or(spec);
    let unit = match amount.as_bytes().last() {
        Some(b'c') => 1,
        Some(b'k' | b'K') => 1024,
        Some(b'M') => 1024 * 1024,
        Some(b'G') => 1 << 30,
        Some(b'0'..=b'9') => 512,
        _ => return Err(bad()),
    };
    let target = number(if unit == 512 {
        amount
    } else {
        &amount[..amount.len() - 1]
    })? as u64;
    let blocks = n.div_ceil(unit);
    Ok(if spec.starts_with('+') {
        blocks > target
    } else if spec.starts_with('-') {
        blocks < target
    } else {
        blocks == target
    })
}
fn allowed(m: &fs::Metadata) -> Result<()> {
    check(m.is_dir() || (m.is_file() && m.nlink() == 1))
}
impl Shell<'_> {
    pub(super) fn checked_path(&self, p: &str) -> Result<PathBuf> {
        let mut path = self.root.to_owned();
        for c in Path::new(p).components() {
            path.push(c);
            match fs::symlink_metadata(&path) {
                Ok(m) => allowed(&m)?,
                Err(e) if e.kind() == io::ErrorKind::NotFound => (),
                Err(e) => return Err(e),
            }
        }
        Ok(path)
    }
    // One bounded traversal for find, du, tree and recursive grep.
    pub(super) fn walk(
        &self,
        name: &str,
        depth: usize,
    ) -> Result<Vec<(String, fs::Metadata, usize)>> {
        let mut stack = vec![(self.path(name)?, 0)];
        let mut entries = Vec::new();
        let mut bytes = 0;
        while let Some((path, level)) = stack.pop() {
            let m = fs::symlink_metadata(&path)?;
            allowed(&m)?;
            let name = self.name(&path)?;
            check(name.len() <= 4096 && name.matches('/').count() <= 64)?;
            if m.is_dir() && level < depth {
                let last = stack.len();
                for e in fs::read_dir(&path)? {
                    let child = e?.path();
                    bytes += child.as_os_str().len();
                    if entries.len() + stack.len() >= 4095 || bytes > 2 * 1024 * 1024 {
                        return Err(io::Error::other("directory walk limit"));
                    }
                    stack.push((child, level + 1));
                }
                stack[last..].sort_unstable_by(|a, b| b.0.cmp(&a.0));
            }
            entries.push((name, m, level));
        }
        Ok(entries)
    }
    fn df(&self, flags: &str, paths: &[&str]) -> Result<String> {
        use std::os::raw::c_int;
        unsafe extern "C" {
            fn fstatvfs(fd: c_int, v: *mut u64) -> c_int;
        }
        for path in paths {
            self.path(path)?.metadata()?;
        }
        let file = File::open(self.root)?;
        // Linux glibc statvfs, x86_64 and AArch64 use the same LP64 layout.
        let mut v = [0u64; 32];
        if unsafe { fstatvfs(file.as_raw_fd(), v.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let (label, total, used, free) = if flags.contains('i') {
            ("Inodes", v[5], v[5].saturating_sub(v[6]), v[7])
        } else {
            (
                "Bytes",
                v[2].saturating_mul(v[1]),
                v[2].saturating_sub(v[3]).saturating_mul(v[1]),
                v[4].saturating_mul(v[1]),
            )
        };
        let pct = used.saturating_mul(100).div_ceil(total.max(1));
        let h = flags.contains('h') && !flags.contains('i');
        Ok(format!(
            "Filesystem {label} Used Available Use% Mounted on\nRAM {} {} {} {pct}% /\n",
            size(total, h),
            size(used, h),
            size(free, h)
        ))
    }
    pub(super) fn list(&self, cmd: &str, mut args: &[&str]) -> Result<String> {
        let mut out = String::new();
        let options = if cmd == "find" {
            String::new()
        } else {
            flags(
                &mut args,
                match cmd {
                    "df" => "hi",
                    "ls" => "laAh1drS",
                    "du" => "ahsb",
                    "tree" => "L",
                    _ => "",
                },
            )?
        };
        let has = |c| options.contains(c);
        if cmd == "df" {
            return self.df(&options, args);
        }
        let mut depth = match cmd {
            "stat" => 0,
            "ls" => usize::from(!has('d')),
            _ => 64,
        };
        let mut predicates = Vec::new();
        if cmd == "tree" && has('L') {
            depth = number(args.first().ok_or_else(bad)?)?;
            check((1..=64).contains(&depth))?;
            args = &args[1..];
        }
        if cmd == "find" {
            let (paths, mut expr) = args.split_at(
                args.iter()
                    .position(|p| p.starts_with('-'))
                    .unwrap_or(args.len()),
            );
            args = paths;
            while let Some((&key, rest)) = expr.split_first() {
                expr = rest;
                if key == "-print" {
                    continue;
                }
                let (&value, tail) = expr.split_first().ok_or_else(bad)?;
                expr = tail;
                match key {
                    "-maxdepth" => depth = number(value)?.min(64),
                    "-name" => predicates.push((key, value)),
                    "-type" if matches!(value, "f" | "d") => predicates.push((key, value)),
                    "-size" => {
                        size_matches(value, 0)?;
                        predicates.push((key, value))
                    }
                    _ => return Err(bad()),
                }
            }
        }
        let mut paths = Vec::new();
        if args.is_empty() {
            paths.push(".".to_owned())
        }
        for &arg in args {
            if cmd == "du" && arg == "*" {
                for (name, _, _) in self.walk(".", 1)?.into_iter().skip(1) {
                    if !name.rsplit('/').next().unwrap_or("").starts_with('.') {
                        paths.push(name)
                    }
                }
            } else {
                paths.push(arg.to_owned())
            }
            check(paths.len() <= 4096)?;
        }
        let mut remaining = 4096usize;
        for path in &paths {
            let mut entries = self.walk(path, depth)?;
            remaining = remaining
                .checked_sub(entries.len())
                .ok_or_else(|| io::Error::other("directory walk limit"))?;
            if cmd == "ls" && depth == 1 && entries[0].1.is_dir() {
                if paths.len() > 1 {
                    row(&mut out, &format!("{path}:"))?
                }
                entries.remove(0);
                if has('S') {
                    entries.sort_by_key(|e| std::cmp::Reverse(e.1.len()));
                }
                if has('r') {
                    entries.reverse()
                }
            }
            let mut total = 0;
            for (full, m, level) in entries {
                let base = full.rsplit('/').next().unwrap_or("");
                if cmd == "du" {
                    if m.is_file() {
                        total += m.len();
                        if has('a') && !has('s') && level != 0 {
                            row(&mut out, &format!("{}\t{full}", size(m.len(), has('h'))))?
                        }
                    }
                    continue;
                }
                if cmd == "ls" && level != 0 && base.starts_with('.') && !has('a') && !has('A') {
                    continue;
                }
                let mut selected = true;
                for &(key, value) in &predicates {
                    selected &= match key {
                        "-type" => m.is_dir() == (value == "d"),
                        "-size" => size_matches(value, m.len())?,
                        _ => glob(value, base)?,
                    };
                }
                if !selected {
                    continue;
                }
                let name = if cmd == "ls" && level > 0 {
                    base
                } else {
                    &full
                };
                if cmd == "stat" || has('l') {
                    push(
                        &mut out,
                        &format!(
                            "{:04o} {} {} {:8} ",
                            m.mode() & 0o7777,
                            m.uid(),
                            m.gid(),
                            size(m.len(), has('h'))
                        ),
                    )?;
                    if cmd == "stat" {
                        push(
                            &mut out,
                            &format!("inode={} links={} mtime={} ", m.ino(), m.nlink(), m.mtime()),
                        )?
                    }
                }
                push(&mut out, name)?;
                if m.is_dir() && name != "/" && cmd != "find" {
                    push(&mut out, "/")?
                }
                push(&mut out, "\n")?;
            }
            if cmd == "du" {
                if options.is_empty() && paths.len() == 1 {
                    row(&mut out, &format!("{total} bytes"))?
                } else {
                    row(&mut out, &format!("{}\t{path}", size(total, has('h'))))?
                }
            }
        }
        Ok(out)
    }
    pub(super) fn modify(&self, cmd: &str, mut args: &[&str]) -> Result<String> {
        match cmd {
            "mktemp" => {
                let opts = flags(&mut args, "d")?;
                check(args.len() <= 1)?;
                let prefix = args
                    .first()
                    .unwrap_or(&"tmp.XXXXXX")
                    .strip_suffix("XXXXXX")
                    .ok_or_else(bad)?;
                use std::hash::{BuildHasher, RandomState};
                let random = RandomState::new();
                for n in 0..64 {
                    let path = self.path(&format!(
                        "{prefix}{:012x}",
                        random.hash_one(n) & 0xffff_ffff_ffff
                    ))?;
                    let result = if opts.contains('d') {
                        fs::create_dir(&path)
                    } else {
                        File::create_new(&path).map(drop)
                    };
                    match result {
                        Ok(()) => return Ok(self.name(&path)? + "\n"),
                        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => (),
                        Err(e) => return Err(e),
                    }
                }
                return Err(io::Error::other("temporary name unavailable"));
            }
            "sync" => {
                // No system-wide sync from the RAM shell.
                if args.is_empty() {
                    File::open(self.root)?.sync_all()?
                }
                for file in args {
                    File::open(self.path(file)?)?.sync_all()?
                }
            }
            "truncate" => {
                let ["-s", n, name] = args else {
                    return Err(bad());
                };
                let bytes = number(n)?;
                limit(bytes)?;
                let path = self.path(name)?;
                check(path != self.root)?;
                OpenOptions::new()
                    .create(true)
                    .truncate(false)
                    .write(true)
                    .open(path)?
                    .set_len(bytes as u64)?;
            }
            "chmod" => {
                let [bits, name] = args else {
                    return Err(bad());
                };
                let mode = u32::from_str_radix(bits, 8).map_err(|_| bad())?;
                let path = self.path(name)?;
                check(path != self.root && mode & !0o700 == 0)?;
                fs::set_permissions(path, fs::Permissions::from_mode(mode))?;
            }
            "chown" | "ln" => {
                return Err(io::Error::other(
                    "ownership changes and links are disabled in RAM",
                ))
            }
            _ => return Err(bad()),
        }
        Ok(String::new())
    }
}

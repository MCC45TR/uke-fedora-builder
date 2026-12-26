// SPDX-License-Identifier: MIT
//! Local head anchors the USB manifest. Parse only regular home file members.
//! No archive paths are handed to a filesystem writer.
use super::*;
use crate::files::{
    self,
    exchange_tools::{anonymous, commit, Digest},
};
use std::{
    collections::BTreeMap,
    io::{Seek, SeekFrom},
};
const MAX: u64 = 512 << 30;
type Index = BTreeMap<String, (u64, String)>;
fn relative(name: &str) -> bool {
    name.len() <= 1024 && !name.contains('|') && name.split('/').all(files::valid)
}
pub(super) struct Inventory {
    prefix: String,
    files: Index,
    memory: usize,
    total: u64,
    selected: Option<(String, File, u64)>,
}
impl Inventory {
    fn new(user: &str) -> Self {
        Self {
            prefix: format!("home/{user}/"),
            files: Index::new(),
            memory: 0,
            total: 0,
            selected: None,
        }
    }
    pub(super) fn visit(
        &mut self,
        path: &str,
        size: i64,
        mut read: impl FnMut(&mut [u8]) -> isize,
    ) -> io::Result<()> {
        let Some(name) = path.strip_prefix(&self.prefix).filter(|s| relative(s)) else {
            return Ok(());
        };
        if self.selected.as_ref().is_some_and(|(p, _, _)| p != name) {
            return Ok(());
        }
        let size = u64::try_from(size).map_err(|_| invalid())?;
        self.total = self.total.checked_add(size).ok_or_else(invalid)?;
        self.memory += name.len() + 192;
        ensure(self.total <= MAX && self.memory <= 24 << 20 && !self.files.contains_key(name))?;
        if let Some((_, _, limit)) = &self.selected {
            ensure(size <= *limit)?;
        }
        let mut hash = Digest::new()?;
        let mut buf = vec![0; 65536];
        let mut left = size;
        while left > 0 {
            let n = usize::try_from(read(&mut buf)).map_err(|_| invalid())?;
            ensure(n > 0 && n <= buf.len() && n as u64 <= left)?;
            hash.update(&buf[..n])?;
            if let Some((_, file, _)) = &mut self.selected {
                file.write_all(&buf[..n])?;
            }
            left -= n as u64;
        }
        self.files.insert(name.into(), (size, hash.finish()?));
        Ok(())
    }
}
fn decrypt(file: File, key: &str, home: &Path, inv: &mut Inventory) -> io::Result<()> {
    let (mut gpg, rx) = gpg_pipe(key, home)?;
    let mut child = gpg
        .args(["--output", "-", "--decrypt"])
        .stdin(file)
        .stdout(Stdio::piped())
        .spawn()?;
    drop(rx);
    drop(gpg);
    let mut stream = child.stdout.take().unwrap();
    let result = scan(stream.as_raw_fd(), None, MAX, Some(inv)).and_then(|_| {
        // Drain tar padding before checking GnuPG's final integrity verdict.
        ensure(io::copy(&mut stream.by_ref().take(1 << 20), &mut io::sink())? < 1 << 20)
    });
    drop(stream);
    if result.is_err() {
        let _ = child.kill();
    }
    let status = child.wait()?;
    result?;
    ensure(status.success())
}
fn small(f: File, cap: u64) -> io::Result<String> {
    ensure(f.metadata()?.is_file() && f.metadata()?.len() <= cap)?;
    let mut text = String::new();
    f.take(cap + 1).read_to_string(&mut text)?;
    ensure(text.len() as u64 <= cap)?;
    Ok(text)
}
fn generation(chain: &str, id: &str) -> io::Result<String> {
    let mut prefix = String::new();
    for line in chain.lines() {
        prefix.push_str(line);
        prefix.push('\n');
        if line.split_once(' ').ok_or_else(invalid)?.0 == id {
            return Ok(prefix);
        }
    }
    Err(deny())
}
fn regular(dir: &File, name: &str) -> io::Result<File> {
    let fd = files::open(dir, name, files::PATH)?;
    let st = fd.metadata()?;
    ensure(st.is_file() && st.nlink() == 1 && st.len() <= MAX)?;
    File::open(format!("/proc/self/fd/{}", fd.as_raw_fd()))
}
fn check_chain(dir: &File, chain: &str) -> io::Result<File> {
    let id = chain
        .lines()
        .last()
        .and_then(|s| s.split_once(' '))
        .ok_or_else(invalid)?
        .0;
    ensure(manifest(chain)? == small(regular(dir, &format!("{id}.sha256"))?, 20000)?)?;
    let mut last = None;
    for line in chain.lines() {
        let (name, sha) = line.split_once(' ').ok_or_else(invalid)?;
        let mut f = regular(dir, &format!("{name}.tar.gpg"))?;
        ensure(hash_line(&out(tool("sha256sum").stdin(f.try_clone()?))?)? == sha)?;
        f.seek(SeekFrom::Start(0))?;
        last = Some(f);
    }
    last.ok_or_else(invalid)
}
fn report(a: &Index, b: Option<&Index>) -> String {
    let mut text = String::from("Regular home files in selected archive members\n");
    for (path, info) in a {
        let tag = match b {
            None => "file",
            Some(other) => match other.get(path) {
                Some(v) if v == info => continue,
                Some(_) => "changed",
                None => "first-only",
            },
        };
        text.push_str(&format!("{tag}\t{}\t{path}\n", info.0));
        if text.len() > 14000 {
            return text + "[truncated]";
        }
    }
    if let Some(other) = b {
        for (path, (size, _)) in other {
            if !a.contains_key(path) {
                text.push_str(&format!("second-only\t{size}\t{path}\n"));
            }
            if text.len() > 14000 {
                return text + "[truncated]";
            }
        }
    }
    text
}
fn restore(who: &Identity, mut f: File, path: &str, expected: &str) -> io::Result<()> {
    // The single-threaded broker forks and drops all groups before publication.
    unsafe extern "C" {
        fn fork() -> i32;
        fn setgroups(n: usize, p: *const u32) -> i32;
        fn setgid(gid: u32) -> i32;
        fn setuid(uid: u32) -> i32;
        fn waitpid(pid: i32, status: *mut i32, flags: i32) -> i32;
        fn _exit(status: i32) -> !;
    }
    let pid = unsafe { fork() };
    ensure(pid >= 0)?;
    if pid == 0 {
        let result = (|| {
            ensure(unsafe {
                setgroups(0, std::ptr::null()) == 0
                    && setgid(who.gid) == 0
                    && setuid(who.uid) == 0
                    && crate::prctl(4, 0usize, 0usize, 0usize, 0usize) == 0
            })?;
            let root = File::open(who.home.to_str().map_err(|_| invalid())?)?;
            ensure(root.metadata()?.uid() == who.uid)?;
            let (d, leaf) = path.rsplit_once('/').unwrap_or(("", path));
            let dir = files::open(&root, d, files::DIR)?;
            let name = CString::new(leaf).map_err(|_| invalid())?;
            let mut target = anonymous(&dir)?;
            f.seek(SeekFrom::Start(0))?;
            io::copy(&mut f, &mut target)?;
            target.sync_all()?;
            target.seek(SeekFrom::Start(0))?;
            let mut hash = Digest::new()?;
            let mut buf = [0; 65536];
            loop {
                let n = target.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                hash.update(&buf[..n])?;
            }
            ensure(hash.finish()? == expected)?;
            commit(&target, &dir, &name)
        })();
        unsafe { _exit(i32::from(result.is_err())) }
    }
    let mut status = 0;
    ensure(unsafe { waitpid(pid, &mut status, 0) } == pid && status == 0)
}

pub(super) fn request(op: u8, arg: &str, user: &str, who: &Identity) -> io::Result<String> {
    let (scope, arg) = if op == 58 {
        (spec(42, arg)?.0, arg)
    } else if arg.starts_with('@') {
        arg.split_once(':').ok_or_else(invalid)?
    } else {
        ("", arg)
    };
    let mask = scope_mask(scope)?;
    if op == 57 && arg.is_empty() {
        let home = format!("home/{user}");
        let roots = backup_roots(&home, mask, Path::new("/opt").try_exists()?)?;
        let paths: Vec<_> = roots.iter().map(|s| format!("/{s}")).collect();
        let bytes = used(&paths.iter().map(String::as_str).collect::<Vec<_>>())?;
        let need = bytes
            .saturating_add(bytes / 8)
            .saturating_add(RESERVE + (128 << 20));
        return Ok(format!(
            "source_bytes={bytes} full_with_reserve_estimate={need} usb_free={}",
            usb().and_then(free).unwrap_or(0)
        ));
    }
    let state = store("vault")?;
    let chain = small(
        File::open(state.join(format!("{user}~{scope}.head")))?,
        16000,
    )?;
    manifest(&chain)?;
    if op == 59 && arg.is_empty() {
        return Ok(chain
            .lines()
            .filter_map(|s| s.split_once(' ').map(|v| v.0))
            .collect::<Vec<_>>()
            .join("\n"));
    }
    crate::maintenance::resources()?;
    let dir = File::open(usb()?)?;
    if op == 53 {
        let selected = if arg.is_empty() {
            chain
        } else {
            generation(&chain, arg)?
        };
        check_chain(&dir, &selected)?;
        return Ok(format!(
            "Verified local head, USB manifest and SHA-256 of {} encrypted generation(s)",
            selected.lines().count()
        ));
    }
    if op == 58 {
        check_chain(&dir, &chain)?;
        return backup(user, who, 42, arg);
    }
    let (id, rest) = arg.split_once('|').ok_or_else(invalid)?;
    let mut second = None;
    let mut target = None;
    let key = match op {
        54 => {
            let (other, key) = rest.split_once('|').ok_or_else(invalid)?;
            second = Some(other);
            key
        }
        55 => rest,
        56 => {
            let (src, rest) = rest.split_once('|').ok_or_else(invalid)?;
            let (dst, key) = rest.split_once('|').ok_or_else(invalid)?;
            let dst = dst.strip_prefix("home/").ok_or_else(invalid)?;
            ensure(relative(src) && relative(dst))?;
            target = Some((src, dst));
            key
        }
        _ => return Err(invalid()),
    };
    validate_key(key)?;
    let home = Path::new("/run").join(format!("uke-gpg-{}", uuid()?));
    fs::DirBuilder::new().mode(0o700).create(&home)?;
    let gp = Staged(home);
    let mut inv = Inventory::new(user);
    if let Some((src, _)) = target {
        let limit = free(&state)?
            .saturating_sub(RESERVE + (128 << 20))
            .min(8 << 30);
        inv.selected = Some((src.to_owned(), anonymous(&File::open(&state)?)?, limit));
    }
    let read = |name: &str, inv: &mut Inventory| {
        decrypt(
            check_chain(&dir, &generation(&chain, name)?)?,
            key,
            &gp.0,
            inv,
        )
    };
    read(id, &mut inv)?;
    if let Some((src, dst)) = target {
        let (size, sha) = inv.files.get(src).ok_or_else(invalid)?;
        budget(Path::new(who.home.to_str().map_err(|_| invalid())?), *size)?;
        restore(who, inv.selected.take().ok_or_else(invalid)?.1, dst, sha)?;
        return Ok(format!("Restored home/{dst} SHA256 {sha}"));
    }
    let mut other = Inventory::new(user);
    if let Some(id) = second {
        read(id, &mut other)?;
    }
    Ok(report(&inv.files, second.map(|_| &other.files)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn compare_and_select() {
        let a = "bfe2d94d-9729-4a41-b1c4-3c55eabbc8f7";
        let b = "0448d56c-0a4c-4b7f-9eaa-0ee503860f3e";
        let line = format!("{a} {}\n", "a".repeat(64));
        let chain = format!("{line}{b} {}\n", "b".repeat(64));
        assert_eq!(generation(&chain, a).unwrap(), line);
        assert_eq!(generation(&chain, b).unwrap(), chain);
        assert!(generation(&chain, "../etc").is_err());
        for s in ["/etc", "a/../b", "file|b", ".", "x//b", "x\ty"] {
            assert!(!relative(s))
        }
        let data = Index::from([("doc".into(), (7, "a".into()))]);
        let other = Index::from([("doc".into(), (7, "b".into()))]);
        assert!(report(&data, Some(&other)).contains("changed\t7\tdoc"));
    }
    #[test]
    #[cfg(target_arch = "x86_64")]
    fn encrypted_generation() {
        let root = std::env::temp_dir().join(format!("uke-generation-{}", uuid().unwrap()));
        fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
        let tmp = Staged(root);
        let root = &tmp.0;
        fs::create_dir_all(root.join("home/test/Documents")).unwrap();
        fs::write(root.join("home/test/Documents/a"), b"abc").unwrap();
        std::os::unix::fs::symlink("/etc", root.join("home/test/link")).unwrap();
        let id = uuid().unwrap();
        let path = root.join(format!("{id}.tar.gpg"));
        let mut tar = tool("tar");
        tar.current_dir(root);
        tar_args(&mut tar, &["home/test"], &root.join("state"));
        let key = "fixture only phrase";
        let sha = encrypt(&mut tar, key, &create(&path).unwrap(), root, 1 << 20).unwrap();
        let chain = format!("{id} {sha}\n");
        let sums = root.join(format!("{id}.sha256"));
        fs::write(&sums, manifest(&chain).unwrap()).unwrap();
        let dir = File::open(root).unwrap();
        let f = check_chain(&dir, &chain).unwrap();
        let mut inv = Inventory::new("test");
        decrypt(f, key, root, &mut inv).unwrap();
        assert_eq!(inv.files.len(), 1);
        assert_eq!(
            inv.files["Documents/a"].1,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        let mut selected = Inventory::new("test");
        selected.selected = Some(("Documents/a".into(), anonymous(&dir).unwrap(), 42));
        decrypt(check_chain(&dir, &chain).unwrap(), key, root, &mut selected).unwrap();
        let mut out = selected.selected.unwrap().1;
        out.seek(SeekFrom::Start(0)).unwrap();
        let mut restored = String::new();
        out.read_to_string(&mut restored).unwrap();
        assert_eq!(restored, "abc");
        assert!(decrypt(
            File::open(&path).unwrap(),
            "bad key",
            root,
            &mut Inventory::new("test")
        )
        .is_err());
        fs::write(&sums, "forged").unwrap();
        assert!(check_chain(&dir, &chain).is_err());
        fs::write(&sums, manifest(&chain).unwrap()).unwrap();
        fs::write(&path, b"altered").unwrap();
        assert!(check_chain(&dir, &chain).is_err());
    }
}

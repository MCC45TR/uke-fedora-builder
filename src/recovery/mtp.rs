// SPDX-License-Identifier: MIT
// Single initiator, one storage, no host-supplied paths. PTP/MTP over FunctionFS.
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
const STORE: u32 = 0x10001;
const OPS: [u16; 12] = [
    0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1006, 0x1007, 0x1008, 0x1009, 0x100b, 0x100c, 0x100d,
];
fn invalid() -> io::Error {
    io::ErrorKind::InvalidData.into()
}
fn le(b: &[u8], off: usize) -> io::Result<u32> {
    Ok(u32::from_le_bytes(
        b.get(off..off + 4).ok_or_else(invalid)?.try_into().unwrap(),
    ))
}
fn word(v: &mut Vec<u8>, n: u16) {
    v.extend(n.to_le_bytes())
}
fn dword(v: &mut Vec<u8>, n: u32) {
    v.extend(n.to_le_bytes())
}
fn string(v: &mut Vec<u8>, s: &str) {
    if s.is_empty() {
        v.push(0);
        return;
    }
    let n = s.encode_utf16().count();
    v.push((n + 1) as u8);
    for c in s.encode_utf16() {
        word(v, c)
    }
    word(v, 0);
}
fn filename(b: &[u8]) -> io::Result<String> {
    let n = *b.first().ok_or_else(invalid)? as usize;
    if n < 2 || b.get(2 * n - 1..=2 * n) != Some(&[0, 0]) {
        return Err(invalid());
    }
    let name = String::from_utf16(
        &b[1..2 * n - 1]
            .chunks_exact(2)
            .map(|s| u16::from_le_bytes([s[0], s[1]]))
            .collect::<Vec<_>>(),
    )
    .map_err(|_| invalid())?;
    if !valid_name(&name) {
        return Err(invalid());
    }
    Ok(name)
}
fn valid_name(s: &str) -> bool {
    !s.is_empty()
        && s != "."
        && s != ".."
        && s.len() <= 254
        && !s.contains(['/', '\\', '\0'])
        && !s.chars().any(char::is_control)
}
fn header(len: u32, kind: u16, op: u16, tx: u32) -> Vec<u8> {
    let mut v = vec![];
    dword(&mut v, len);
    word(&mut v, kind);
    word(&mut v, op);
    dword(&mut v, tx);
    v
}
fn descriptors() -> Vec<u8> {
    let mut d = vec![];
    for n in [3, 132, 7, 4, 4, 7] {
        dword(&mut d, n)
    }
    for size in [64, 512, 1024] {
        d.extend([9, 4, 0, 0, 3, 6, 1, 1, 1]);
        for addr in [0x81, 0x02] {
            d.extend([7, 5, addr, 2]);
            word(&mut d, size);
            d.push(0);
            if size == 1024 {
                d.extend([6, 48, 15, 0, 0, 0]);
            }
        }
        d.extend([7, 5, 0x83, 3, 28, 0, 6]);
        if size == 1024 {
            d.extend([6, 48, 0, 0, 28, 0]);
        }
    }
    d
}
const FORMATS: &[u16] = &[0x3000, 0x3001, 0x3800, 0x3801, 0x380b, 0xb982];
fn media_format(path: &Path) -> Option<u16> {
    match path.extension()?.to_str()?.to_ascii_lowercase().as_str() {
        "jpg" | "jpeg" => Some(0x3801),
        "png" => Some(0x380b),
        "mp4" => Some(0xb982),
        "webp" | "heic" => Some(0x3800),
        _ => None,
    }
}
struct Tree {
    root: PathBuf,
    objects: Vec<(u32, PathBuf)>,
}
impl Tree {
    fn add(&mut self, parent: u32, path: PathBuf) -> io::Result<u32> {
        if let Some(i) = self.objects.iter().position(|(_, p)| *p == path) {
            return Ok(i as u32 + 1);
        }
        if self.objects.len() >= 50000 {
            return Err(invalid());
        }
        self.objects.push((parent, path));
        Ok(self.objects.len() as u32)
    }
    fn object(&self, id: u32) -> io::Result<(u32, PathBuf)> {
        let (parent, p) = self
            .objects
            .get(id.wrapping_sub(1) as usize)
            .ok_or_else(invalid)?;
        // Recovery is the sole mounted writer. Reject links on every lookup,
        // including stale handles whose directories have been replaced.
        let m = p.symlink_metadata()?;
        if p.canonicalize()? != *p
            || !p.starts_with(&self.root)
            || (!m.is_dir() && (!m.is_file() || m.nlink() != 1))
        {
            return Err(invalid());
        }
        Ok((*parent, p.clone()))
    }
    fn directory(&self, id: u32) -> io::Result<PathBuf> {
        if id == 0 || id == u32::MAX {
            return Ok(self.root.clone());
        }
        let p = self.object(id)?.1;
        if p.is_dir() {
            Ok(p)
        } else {
            Err(invalid())
        }
    }
    fn list(&mut self, parent: u32) -> io::Result<Vec<u32>> {
        let mut result = vec![];
        for item in fs::read_dir(self.directory(parent)?)? {
            let item = item?;
            let m = item.metadata()?;
            if !item.file_name().to_str().is_some_and(valid_name)
                || (!m.is_dir() && (!m.is_file() || m.nlink() != 1))
            {
                continue;
            }
            result.push(self.add(if parent == u32::MAX { 0 } else { parent }, item.path())?);
        }
        Ok(result)
    }
}
fn receive(
    input: &mut impl Read,
    op: u16,
    tx: u32,
    max: u32,
    writer: &mut impl Write,
) -> io::Result<u32> {
    let mut buf = [0u8; 65536];
    let n = input.read(&mut buf)?;
    if n < 12 {
        return Err(invalid());
    }
    let len = le(&buf, 0)?;
    if len < n as u32 || len - 12 > max || buf[..12] != header(len, 2, op, tx) {
        return Err(invalid());
    }
    writer.write_all(&buf[12..n])?;
    let mut left = len - n as u32;
    while left > 0 {
        let n = input.read(&mut buf)?;
        if n == 0 || n > left as usize {
            return Err(invalid());
        }
        writer.write_all(&buf[..n])?;
        left -= n as u32;
    }
    Ok(len - 12)
}
fn capacity(n: i32) -> u64 {
    if cfg!(test) {
        8 << 30
    } else {
        unsafe {
            super::storage(if Path::new("/system").is_dir() {
                n
            } else {
                n + 2
            })
        }
    }
}
fn serve(
    model: &str,
    mut input: File,
    mut out: File,
    mut tree: Tree,
    readonly: bool,
) -> io::Result<()> {
    let mut session = false;
    let mut pending = None;
    loop {
        let mut command = [0u8; 1024];
        let n = input.read(&mut command)?;
        let c = &command[..n];
        if !(12..=32).contains(&n) || n % 4 != 0 || le(c, 0)? != n as u32 || c[4..6] != [1, 0] {
            return Err(invalid());
        }
        let op = u16::from_le_bytes([c[6], c[7]]);
        let tx = le(c, 8)?;
        let param = |i: usize| le(c, 12 + 4 * i);
        let mut data = vec![];
        let mut params = vec![];
        let mut code = 0x2001;
        if !session && op != 0x1001 && op != 0x1002 {
            code = 0x2003
        } else {
            match op {
                0x100b..=0x100d if readonly => code = 0x200e,
                0x1001 => {
                    word(&mut data, 100);
                    dword(&mut data, 6);
                    word(&mut data, 100);
                    string(&mut data, "microsoft.com: 1.0;");
                    word(&mut data, 0);
                    let ops = if readonly { &OPS[..9] } else { &OPS[..] };
                    dword(&mut data, ops.len() as u32);
                    for &i in ops {
                        word(&mut data, i)
                    }
                    for n in [0, 0, 0, FORMATS.len() as u32] {
                        dword(&mut data, n)
                    }
                    for &code in FORMATS {
                        word(&mut data, code);
                    }
                    for s in ["Xiaomi", model, super::VERSION, "00000001"] {
                        string(&mut data, s)
                    }
                }
                0x1002 => {
                    session = true;
                    pending = None;
                    tree.objects.clear();
                }
                0x1003 => {
                    session = false;
                    pending = None;
                    tree.objects.clear();
                }
                0x1004 => {
                    dword(&mut data, 1);
                    dword(&mut data, STORE)
                }
                0x1005 => {
                    for n in [3, 2, readonly as u16] {
                        word(&mut data, n)
                    }
                    for n in [0, 1] {
                        data.extend(capacity(n).to_le_bytes())
                    }
                    dword(&mut data, u32::MAX);
                    string(&mut data, "Home");
                    string(&mut data, "Uke");
                }
                0x1006 | 0x1007 => {
                    let list = tree.list(param(2).unwrap_or(u32::MAX))?;
                    if op == 0x1006 {
                        dword(&mut params, list.len() as u32)
                    } else {
                        dword(&mut data, list.len() as u32);
                        for id in list {
                            dword(&mut data, id)
                        }
                    }
                }
                0x1008 => {
                    let (parent, p) = tree.object(param(0)?)?;
                    let dir = p.is_dir();
                    dword(&mut data, STORE);
                    word(
                        &mut data,
                        if dir {
                            0x3001
                        } else {
                            media_format(&p).unwrap_or(0x3000)
                        },
                    );
                    word(&mut data, 0);
                    dword(
                        &mut data,
                        if dir {
                            0
                        } else {
                            p.metadata()?.len().min(u32::MAX as u64) as u32
                        },
                    );
                    data.resize(38, 0);
                    dword(&mut data, parent);
                    word(&mut data, dir as u16);
                    data.resize(52, 0);
                    string(
                        &mut data,
                        p.file_name().unwrap().to_str().ok_or_else(invalid)?,
                    );
                    unsafe extern "C" {
                        fn object_time(seconds: i64, buffer: *mut u8) -> i32;
                    }
                    let mut date = [0u8; 17];
                    data.push(0);
                    if unsafe { object_time(p.metadata()?.mtime(), date.as_mut_ptr()) } == 16 {
                        string(
                            &mut data,
                            std::str::from_utf8(&date[..16]).map_err(|_| invalid())?,
                        );
                    } else {
                        data.push(0)
                    }
                    data.push(0);
                }
                0x1009 => {
                    let (_, p) = tree.object(param(0)?)?;
                    let mut f = File::open(&p)?;
                    let size = f.metadata()?.len();
                    if !p.is_file() || size > u32::MAX as u64 - 12 {
                        return Err(invalid());
                    }
                    let mut packet = header(size as u32 + 12, 2, op, tx);
                    let first = size.min(65536 - 12) as usize;
                    packet.resize(12 + first, 0);
                    f.read_exact(&mut packet[12..])?;
                    out.write_all(&packet)?;
                    if io::copy(&mut f, &mut out)? != size - first as u64 {
                        return Err(invalid());
                    }
                }
                0x100b => {
                    let (_, p) = tree.object(param(0)?)?;
                    if p.is_dir() {
                        fs::remove_dir(p)?
                    } else {
                        fs::remove_file(p)?
                    }
                }
                0x100c => {
                    let mut info = vec![];
                    receive(&mut input, op, tx, 4096, &mut info)?;
                    let parent = param(1)?;
                    let folder = tree.directory(parent)?;
                    let name = filename(info.get(52..).ok_or_else(invalid)?)?;
                    let p = folder.join(name);
                    if p.try_exists()? {
                        return Err(invalid());
                    }
                    let id = tree.add(if parent == u32::MAX { 0 } else { parent }, p.clone())?;
                    let len = le(&info, 8)?;
                    pending = None;
                    if info[4..6] == [1, 0x30] {
                        fs::create_dir(&p)?
                    } else if u64::from(len) + 1_073_741_824 < capacity(1) {
                        pending = Some((p, len))
                    } else {
                        return Err(invalid());
                    }
                    for v in [STORE, parent, id] {
                        dword(&mut params, v)
                    }
                }
                0x100d => {
                    let (p, len) = pending.take().ok_or_else(invalid)?;
                    let mut f = OpenOptions::new()
                        .write(true)
                        .create_new(true)
                        .mode(0o600)
                        .open(&p)?;
                    if receive(&mut input, op, tx, len, &mut f).ok() != Some(len)
                        || f.sync_all().is_err()
                    {
                        fs::remove_file(p)?;
                        return Err(invalid());
                    }
                }
                _ => code = 0x2005,
            }
        }
        if !data.is_empty() {
            let mut v = header(data.len() as u32 + 12, 2, op, tx);
            v.extend(data);
            out.write_all(&v)?
        }
        let mut v = header(params.len() as u32 + 12, 3, code, tx);
        v.extend(params);
        out.write_all(&v)?;
    }
}
pub fn worker(login: &str, offline: bool, readonly: bool) -> io::Result<()> {
    let model = super::preferences::model();
    let root = Path::new("/");
    let dir = Path::new(if offline {
        "/dev/mtp"
    } else {
        "/run/uke-recovery-ffs"
    });
    if root.canonicalize()? != root || !root.symlink_metadata()?.is_dir() {
        return Err(invalid());
    }
    let mut ep = OpenOptions::new()
        .read(true)
        .write(true)
        .open(dir.join("ep0"))?;
    ep.write_all(&descriptors())?;
    let mut strings = vec![];
    for i in [2, 22, 1, 1] {
        dword(&mut strings, i)
    }
    word(&mut strings, 0x409);
    strings.extend(b"MTP\0");
    ep.write_all(&strings)?;
    let input = File::open(dir.join("ep2"))?;
    let out = OpenOptions::new().write(true).open(dir.join("ep1"))?;
    let _events = OpenOptions::new().write(true).open(dir.join("ep3"))?;
    {
        let id = super::fedora::account_at(
            login,
            if offline {
                Path::new(super::ROOT)
            } else {
                root
            },
        )?;
        unsafe extern "C" {
            fn chroot(path: *const std::ffi::c_char) -> i32;
            fn chdir(path: *const std::ffi::c_char) -> i32;
            fn setgroups(count: usize, groups: *const u32) -> i32;
            fn setgid(gid: u32) -> i32;
            fn setuid(uid: u32) -> i32;
        }
        if unsafe {
            chroot(id.home.as_ptr()) != 0
                || chdir(c"/".as_ptr()) != 0
                || setgroups(0, std::ptr::null()) != 0
                || setgid(id.gid) != 0
                || setuid(id.uid) != 0
        } {
            return Err(invalid());
        }
    }
    loop {
        let mut msg = [0u8; 12];
        ep.read_exact(&mut msg)?;
        if msg[8] == 2 {
            break;
        }
        if msg[8] == 1 || msg[8] == 3 {
            return Err(invalid());
        }
    }
    std::thread::spawn(move || {
        let mut msg = [0u8; 12];
        while ep.read_exact(&mut msg).is_ok() {
            match msg[8] {
                1 | 3 => break,
                4 if msg[1] == 0x67 => {
                    if ep.write_all(&[4, 0, 1, 32]).is_err() {
                        break;
                    }
                }
                4 => break,
                _ => (),
            }
        }
        std::process::exit(0)
    });
    serve(
        model,
        input,
        out,
        Tree {
            root: root.into(),
            objects: vec![],
        },
        readonly,
    )
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn confinement() {
        let dir = std::env::temp_dir().join(format!("uke-mtp-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let mut tree = Tree {
            root: dir.clone(),
            objects: vec![],
        };
        fs::write(dir.join("normal"), b"sample").unwrap();
        std::os::unix::fs::symlink("/etc", dir.join("linked")).unwrap();
        fs::write(dir.join("hard"), b"hard").unwrap();
        fs::hard_link(dir.join("hard"), dir.join("alias")).unwrap();
        assert_eq!(tree.list(0).unwrap().len(), 1);
        assert!(tree.object(0).is_err());
        fs::remove_file(dir.join("normal")).unwrap();
        std::os::unix::fs::symlink("/etc/passwd", dir.join("normal")).unwrap();
        assert!(tree.object(1).is_err());
        fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn frames() {
        assert_eq!(media_format(Path::new("photo.JPEG")), Some(0x3801));
        assert_eq!(media_format(Path::new("photo.png")), Some(0x380b));
        assert_eq!(media_format(Path::new("photo.jpg.zip")), None);
        assert_eq!(descriptors().len(), 132);
        assert_eq!(&descriptors()[126..], &[6, 48, 0, 0, 28, 0]);
        for s in ["../etc", "..", "a/b", "a\\b", "/", ""] {
            let mut v = vec![];
            string(&mut v, s);
            assert!(filename(&v).is_err())
        }
        let mut b = header(15, 2, 0x100d, 1);
        b.extend(b"abc");
        let mut out = vec![];
        assert_eq!(
            receive(&mut b.as_slice(), 0x100d, 1, 3, &mut out).unwrap(),
            3
        );
        assert_eq!(&out, b"abc");
        assert!(receive(&mut b.as_slice(), 0x100d, 2, 3, &mut out).is_err());
    }
}

#[cfg(test)]
#[test]
fn round_trip() {
    use std::os::{fd::OwnedFd, unix::net::UnixDatagram};
    use std::time::Duration;
    let dir = std::env::temp_dir().join(format!("uke-transfers-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    let home = dir.clone();
    let (host, server) = UnixDatagram::pair().unwrap();
    host.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
    let f = File::from(OwnedFd::from(server));
    let thread = std::thread::spawn(move || {
        serve(
            "POCO Pad X1",
            f.try_clone().unwrap(),
            f,
            Tree {
                root: home,
                objects: vec![],
            },
            false,
        )
    });
    let send = |kind, op, tx, payload: &[u8]| {
        let mut pkt = header(12 + payload.len() as u32, kind, op, tx);
        pkt.extend(payload);
        host.send(&pkt).unwrap();
    };
    let read = || {
        let mut buf = [0; 512];
        let n = host.recv(&mut buf).unwrap();
        buf[..n].to_vec()
    };
    send(1, 0x1002, 0, &1u32.to_le_bytes());
    assert_eq!(read(), header(12, 3, 0x2001, 0));
    let mut args = vec![];
    dword(&mut args, STORE);
    dword(&mut args, u32::MAX);
    let mut info = vec![0u8; 52];
    info[8] = 5;
    string(&mut info, "sample");
    send(1, 0x100c, 1, &args);
    send(2, 0x100c, 1, &info);
    let reply = read();
    assert_eq!(le(&reply, 20).unwrap(), 1);
    send(1, 0x100d, 2, &[]);
    send(2, 0x100d, 2, b"hello");
    assert_eq!(read(), header(12, 3, 0x2001, 2));
    assert_eq!(fs::read(dir.join("sample")).unwrap(), b"hello");
    send(1, 0x1009, 3, &1u32.to_le_bytes());
    assert_eq!(&read()[12..], b"hello");
    assert_eq!(read(), header(12, 3, 0x2001, 3));
    send(1, 0x100b, 4, &1u32.to_le_bytes());
    assert_eq!(read(), header(12, 3, 0x2001, 4));
    host.send(b"x").unwrap();
    assert!(thread.join().unwrap().is_err());
    fs::remove_dir(dir).unwrap();
}

#[test]
fn readonly_denies_upload_and_deletion() {
    use std::os::{fd::OwnedFd, unix::net::UnixDatagram};
    let (host, server) = UnixDatagram::pair().unwrap();
    host.set_read_timeout(Some(std::time::Duration::from_secs(2)))
        .unwrap();
    let f = File::from(OwnedFd::from(server));
    let thread = std::thread::spawn(move || {
        serve(
            "Uke",
            f.try_clone().unwrap(),
            f,
            Tree {
                root: "/".into(),
                objects: vec![],
            },
            true,
        )
    });
    for (op, code) in [
        (0x1002, 0x2001),
        (0x100b, 0x200e),
        (0x100c, 0x200e),
        (0x100d, 0x200e),
    ] {
        host.send(&header(12, 1, op, 1)).unwrap();
        let mut buf = [0; 64];
        let n = host.recv(&mut buf).unwrap();
        assert_eq!(&buf[..n], header(12, 3, code, 1));
    }
    host.send(b"x").unwrap();
    assert!(thread.join().unwrap().is_err());
}

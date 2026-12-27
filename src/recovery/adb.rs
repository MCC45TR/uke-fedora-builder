// SPDX-License-Identifier: MIT
// ADB 1.0, one transport and one stream at a time. No TCP listener, PTY, or exec.
#[cfg(test)]
mod tests {
    #[test]
    #[ignore = "PC test, needs 65 MiB scratch and Recovery memory reserve"]
    fn sideload_full_and_partial_blocks() {
        use std::io::{Seek, SeekFrom};
        use std::os::unix::net::UnixStream;
        use std::time::Duration;
        let size = (64 << 20) + 713usize;
        let path = std::env::temp_dir().join(format!("uke-bulk-{}", std::process::id()));
        let mut f = File::options()
            .create_new(true)
            .write(true)
            .read(true)
            .open(&path)
            .unwrap();
        std::fs::remove_file(path).unwrap();
        let (client, mut host) = UnixStream::pair().unwrap();
        let (ipc, controller) = UnixDatagram::pair().unwrap();
        for stream in [&client, &host] {
            stream
                .set_read_timeout(Some(Duration::from_secs(10)))
                .unwrap();
            stream
                .set_write_timeout(Some(Duration::from_secs(10)))
                .unwrap();
        }
        ipc.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        controller
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        let mut link = Link {
            output: client.try_clone().unwrap(),
            input: client,
            local: 1,
            remote: 2,
            receive_limit: SIDELOAD_MAX,
            aligned: false,
            closed: false,
            buffer: vec![],
        };
        let pattern = |i: usize, n: usize| {
            let mut v = vec![(i % 251) as u8; n];
            if i == 0 {
                v[..4].copy_from_slice(b"PK\x03\x04");
            }
            v
        };
        let worker = std::thread::spawn(move || {
            let ok = wire(*b"OKAY", 2, 1, &[]).unwrap();
            for (i, at) in (0..size).step_by(SIDELOAD_MAX).enumerate() {
                let request = packet(&mut host).unwrap();
                assert_eq!(request.data, format!("{i:08}").as_bytes());
                host.write_all(&ok).unwrap();
                let v = pattern(i, SIDELOAD_MAX.min(size - at));
                let mut frame = wire(*b"WRTE", 2, 1, &[]).unwrap();
                frame[12..16].copy_from_slice(&(v.len() as u32).to_le_bytes());
                frame[16..20].copy_from_slice(&sum(&v).to_le_bytes());
                host.write_all(&frame).unwrap();
                host.write_all(&v).unwrap();
                assert_eq!(packet(&mut host).unwrap().cmd, *b"OKAY");
            }
            let mut progress = 0;
            loop {
                let mut buf = [0; 8];
                let n = controller.recv(&mut buf).unwrap();
                match &buf[..n] {
                    [b'%', v] => {
                        assert!(*v >= progress);
                        progress = *v;
                    }
                    b"P" => {
                        assert_eq!(progress, 100);
                        controller.send(b"Y").unwrap();
                        break;
                    }
                    _ => panic!(),
                }
            }
            assert_eq!(packet(&mut host).unwrap().data, b"DONEDONE");
            host.write_all(&ok).unwrap();
        });
        link.stage(&ipc, &mut f, &format!("{size}:{SIDELOAD_MAX}"))
            .unwrap();
        worker.join().unwrap();
        assert_eq!(f.metadata().unwrap().len(), size as u64);
        f.seek(SeekFrom::Start(0)).unwrap();
        for (i, at) in (0..size).step_by(SIDELOAD_MAX).enumerate() {
            let mut b = vec![0; SIDELOAD_MAX.min(size - at)];
            f.read_exact(&mut b).unwrap();
            assert!(b == pattern(i, b.len()));
        }
    }
    #[test]
    fn bulk_packet_boundaries() {
        use std::collections::VecDeque;
        struct Usb(VecDeque<Vec<u8>>);
        impl Read for Usb {
            fn read(&mut self, b: &mut [u8]) -> io::Result<usize> {
                let v = self.0.pop_front().ok_or_else(denied)?;
                assert!(v.len() <= b.len());
                b[..v.len()].copy_from_slice(&v);
                Ok(v.len())
            }
        }
        for n in [64usize, 512, 1024, 4096, 65536] {
            let bytes = vec![0x55; n];
            let mut frame = wire(*b"WRTE", 1, 2, &[]).unwrap();
            frame[12..16].copy_from_slice(&(n as u32).to_le_bytes());
            frame[16..20].copy_from_slice(&sum(&bytes).to_le_bytes());
            for terminated in [false, true] {
                let mut pieces = VecDeque::from([frame.clone(), bytes.clone()]);
                if terminated {
                    pieces.push_back(Vec::new());
                }
                pieces.push_back(wire(*b"CLSE", 1, 2, &[]).unwrap());
                let mut link = Link {
                    input: Usb(pieces),
                    output: Vec::new(),
                    aligned: false,
                    receive_limit: SIDELOAD_MAX,
                    local: 2,
                    remote: 1,
                    closed: false,
                    buffer: Vec::new(),
                };
                assert_eq!(link.receive().unwrap().data, bytes);
                assert_eq!(link.receive().unwrap().cmd, *b"CLSE");
            }
            if n > MAX {
                assert!(receive_packet(&mut frame.as_slice(), false, MAX).is_err());
            }
        }
        let h = wire(*b"CLSE", 1, 2, &[]).unwrap();
        for (pieces, ok) in [
            (vec![vec![], h.clone()], false),
            (vec![vec![], vec![], h.clone()], true),
            (vec![h[..7].to_vec(), vec![], h[7..].to_vec()], true),
        ] {
            assert!(receive_packet(&mut Usb(pieces.into()), ok, MAX).is_err());
        }
    }
    use super::*;
    #[test]
    fn descriptors_and_packet_boundaries() {
        let d = descriptors();
        assert_eq!(d.len(), 105);
        assert_eq!(&d[86..92], &[6, 48, 15, 0, 0, 0]);
        assert_eq!(&d[99..105], &[6, 48, 15, 0, 0, 0]);
        assert_eq!(&d[29..32], &[255, 66, 1]);
        let data = wire(*b"WRTE", 1, 7, b"help").unwrap();
        let mut expected = data.clone();
        let msg = packet(&mut expected.as_slice()).unwrap();
        assert_eq!(msg.data, b"help");
        expected[24] ^= 1;
        assert!(packet(&mut expected.as_slice()).is_err());
        expected[12..16].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(packet(&mut expected.as_slice()).is_err());
        assert!(wire(*b"WRTE", 1, 7, &[0; 4097]).is_err());
    }
    #[test]
    fn only_flat_sdcard_paths_and_bounded_sideload() {
        assert_eq!(filename("/sdcard/recovery.txt").unwrap(), "recovery.txt");
        for s in [
            "/",
            "../secret",
            "/sdcard/..",
            "/sdcard/.ssh",
            "/sdcard/",
            "/sdcard/dir/test",
            "/sdcard/\n",
            "/home/a",
        ] {
            assert!(filename(s).is_err(), "{s}");
        }
        assert_eq!(parameters("65537:65536").unwrap(), (65537, 65536));
        for size in ["0:65536", "4:0", "1:1048576000", "99999999999:4096", "4:-1"] {
            assert!(parameters(size).is_err());
        }
    }
    #[test]
    fn invalid_key_never_authorizes() {
        assert!(parse_key(&[65; 700]).is_err());
        assert!(!verified(&[0; 524], &[1; 20], &[0; 256]));
    }
    #[test]
    fn no_open_or_public_key_before_proof() {
        let (ipc, controller) = UnixDatagram::pair().unwrap();
        controller.set_nonblocking(true).unwrap();
        for response in [
            wire(*b"OPEN", 1, 0, b"shell:id\0").unwrap(),
            wire(*b"AUTH", 3, 0, b"invalid key\0").unwrap(),
            wire(*b"AUTH", 2, 0, &[0; 256]).unwrap(),
        ] {
            let mut bytes = wire(*b"CNXN", 0x01000000, 4096, b"host::\0").unwrap();
            bytes.extend(response);
            let mut link = Link {
                aligned: false,
                receive_limit: MAX,
                input: bytes.as_slice(),
                output: Vec::new(),
                local: 0,
                remote: 0,
                buffer: vec![],
                closed: false,
            };
            assert!(link.auth(&ipc, &[], false).is_err());
            let mut sent = link.output.as_slice();
            while !sent.is_empty() {
                let p = packet(&mut sent).unwrap();
                assert_eq!((p.cmd, p.a, p.data.len()), (*b"AUTH", 1, 20));
            }
            assert_eq!(
                controller.recv(&mut [0; 524]).unwrap_err().kind(),
                io::ErrorKind::WouldBlock
            );
        }
    }
}

use super::{check, denied, space};
use std::{
    ffi::{c_int, c_void},
    fs::File,
    io::{self, Read, Write},
    os::unix::{fs::MetadataExt, net::UnixDatagram},
};

pub(super) type Key = [u8; 524];
type Ptr = *mut c_void;
unsafe extern "C" {
    fn SHA256(data: *const u8, n: usize, out: *mut u8) -> *mut u8;
    fn EVP_DecodeBlock(dst: *mut u8, src: *const u8, n: c_int) -> c_int;
    fn BN_lebin2bn(data: *const u8, n: c_int, b: Ptr) -> Ptr;
    fn BN_free(b: Ptr);
    fn RSA_new() -> Ptr;
    fn RSA_free(k: Ptr);
    fn RSA_set0_key(k: Ptr, n: Ptr, e: Ptr, d: Ptr) -> c_int;
    fn RSA_verify(
        kind: c_int,
        token: *const u8,
        len: u32,
        sig: *const u8,
        n: u32,
        key: Ptr,
    ) -> c_int;
    fn getrandom(buf: *mut u8, n: usize, flags: u32) -> isize;
}

pub(super) fn fingerprint(k: &Key) -> String {
    let mut hash = [0; 32];
    if unsafe { SHA256(k.as_ptr(), k.len(), hash.as_mut_ptr()) }.is_null() {
        return String::new();
    }
    hash.iter().map(|b| format!("{b:02X}")).collect()
}

pub(super) fn valid(k: &Key) -> bool {
    // Android's RSA public key structure, little-endian words. Never use
    // host supplied Montgomery parameters for signature verification.
    k[..4] == 64_u32.to_le_bytes()
        && k[8] & 1 == 1
        && k[263] & 128 != 0
        && k[520..] == 65537u32.to_le_bytes()
}

fn parse_key(data: &[u8]) -> io::Result<Key> {
    let s = data
        .split(|x| matches!(x, b' ' | 0))
        .next()
        .ok_or_else(denied)?;
    check(s.len() == 700 && s[699] == b'=')?;
    let mut decoded = [0u8; 525];
    check(unsafe { EVP_DecodeBlock(decoded.as_mut_ptr(), s.as_ptr(), 700) } == 525)?;
    let k: Key = decoded[..524].try_into().unwrap();
    check(valid(&k))?;
    Ok(k)
}

fn verified(k: &Key, token: &[u8; 20], signature: &[u8]) -> bool {
    if !valid(k) || signature.len() != 256 {
        return false;
    }
    // ADB AUTH signs the raw, random 20-byte challenge as an SHA1 digest.
    unsafe {
        let null = std::ptr::null_mut();
        let key = RSA_new();
        let n = BN_lebin2bn(k[8..].as_ptr(), 256, null);
        let e = BN_lebin2bn(k[520..].as_ptr(), 4, null);
        if key.is_null() || n.is_null() || e.is_null() || RSA_set0_key(key, n, e, null) != 1 {
            BN_free(n);
            BN_free(e);
            RSA_free(key);
            return false;
        }
        let good = RSA_verify(64, token.as_ptr(), 20, signature.as_ptr(), 256, key) == 1;
        RSA_free(key);
        good
    }
}

pub(super) fn descriptors() -> Vec<u8> {
    let mut b = Vec::new();
    for n in [3u32, 105, 7, 3, 3, 5] {
        b.extend(n.to_le_bytes())
    }
    for size in [64u16, 512, 1024] {
        b.extend([9, 4, 0, 0, 2, 0xff, 0x42, 1, 1]);
        for ep in [1, 0x82] {
            b.extend([7, 5, ep, 2]);
            b.extend(size.to_le_bytes());
            b.push(0);
            if size == 1024 {
                b.extend([6, 48, 15, 0, 0, 0]);
            }
        }
    }
    b
}

const MAX: usize = 4096;
struct Packet {
    cmd: [u8; 4],
    a: u32,
    b: u32,
    data: Vec<u8>,
}
fn sum(data: &[u8]) -> u32 {
    data.iter().map(|&x| u32::from(x)).sum()
}
fn wire(cmd: [u8; 4], a: u32, b: u32, p: &[u8]) -> io::Result<Vec<u8>> {
    check(p.len() <= MAX)?;
    let c = u32::from_le_bytes(cmd);
    let mut out = Vec::with_capacity(p.len() + 24);
    for n in [c, a, b, p.len() as u32, sum(p), !c] {
        out.extend(n.to_le_bytes())
    }
    out.extend(p);
    Ok(out)
}
#[cfg(test)]
fn packet(input: &mut impl Read) -> io::Result<Packet> {
    receive_packet(input, false, MAX)
}
const SIDELOAD_MAX: usize = 64 * 1024;

fn receive_packet(input: &mut impl Read, mut aligned: bool, max: usize) -> io::Result<Packet> {
    let mut h = [0u8; 24];
    // A host may terminate a packet-aligned bulk transfer with one zero
    // packet. Never skip padding inside a header or in the payload.
    let got = loop {
        match input.read(&mut h) {
            Ok(0) if aligned => aligned = false,
            Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(n) => break n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    };
    input.read_exact(&mut h[got..])?;
    let num = |i: usize| u32::from_le_bytes(h[i..i + 4].try_into().unwrap());
    let len = num(12) as usize;
    check(num(0) == !num(20) && len <= max)?;
    let mut data = vec![0; len];
    input.read_exact(&mut data)?;
    let cmd = h[..4].try_into().unwrap();
    // The initial version negotiation can already omit the checksum.
    check(num(16) == sum(&data) || (cmd == *b"CNXN" && num(4) >= 0x01000001 && num(16) == 0))?;
    Ok(Packet {
        cmd,
        a: num(4),
        b: num(8),
        data,
    })
}
struct Link<R, W> {
    aligned: bool,
    receive_limit: usize,
    input: R,
    output: W,
    local: u32,
    remote: u32,
    buffer: Vec<u8>,
    closed: bool,
}
impl<R: Read, W: Write> Link<R, W> {
    fn receive(&mut self) -> io::Result<Packet> {
        let p = receive_packet(&mut self.input, self.aligned, self.receive_limit)?;
        self.aligned = !p.data.is_empty() && p.data.len() % 64 == 0;
        Ok(p)
    }
    fn send(&mut self, op: &[u8; 4], a: u32, b: u32, p: &[u8]) -> io::Result<()> {
        let v = wire(*op, a, b, p)?;
        self.output.write_all(&v[..24])?;
        self.output.write_all(&v[24..])
    }
    fn reply(&mut self, op: &[u8; 4], p: &[u8]) -> io::Result<()> {
        self.send(op, self.local, self.remote, p)
    }
    fn auth(&mut self, ipc: &UnixDatagram, keys: &[Key], sideload: bool) -> io::Result<()> {
        let hello = self.receive()?;
        check(hello.cmd == *b"CNXN" && hello.a >= 0x01000000 && hello.b >= MAX as u32)?;
        let mut signatures = vec![];
        let mut token = [0; 20];
        check(unsafe { getrandom(token.as_mut_ptr(), 20, 0) } == 20)?;
        loop {
            self.send(b"AUTH", 1, 0, &token)?;
            let p = self.receive()?;
            check(p.cmd == *b"AUTH" && p.b == 0)?;
            match p.a {
                2 if p.data.len() == 256 && signatures.len() < 16 => {
                    if keys.iter().any(|k| verified(k, &token, &p.data)) {
                        break;
                    }
                    signatures.push(p.data);
                }
                3 => {
                    let k = parse_key(&p.data)?;
                    // The key message alone is not proof of possession.
                    check(signatures.iter().any(|sig| verified(&k, &token, sig)))?;
                    ipc.send(&k)?;
                    consent(ipc)?;
                    break;
                }
                _ => return Err(denied()),
            }
        }
        ipc.send(b"A")?;
        if sideload {
            self.receive_limit = (hello.b as usize).min(SIDELOAD_MAX);
        }
        let state = if sideload { "sideload" } else { "recovery" };
        self.send(
            b"CNXN",
            0x01000000,
            self.receive_limit as u32,
            format!("{state}::ro.product.name=uke;ro.product.model=Uke;ro.product.device=uke;\0")
                .as_bytes(),
        )
    }
    fn pump(&mut self, ack: bool) -> io::Result<()> {
        while !self.closed {
            let p = self.receive()?;
            check(p.a == self.remote && p.b == self.local)?;
            match &p.cmd {
                b"CLSE" => {
                    self.closed = true;
                    break;
                }
                b"OKAY" if ack => return Ok(()),
                b"WRTE" if !p.data.is_empty() => {
                    check(self.buffer.len() + p.data.len() <= 131072)?;
                    self.buffer.extend(p.data);
                    self.reply(b"OKAY", &[])?;
                    if !ack {
                        return Ok(());
                    }
                }
                _ => return Err(denied()),
            }
        }
        Err(io::ErrorKind::UnexpectedEof.into())
    }
    fn take_bytes(&mut self, n: usize) -> io::Result<Vec<u8>> {
        check(n <= 65536)?;
        while self.buffer.len() < n {
            self.pump(false)?;
        }
        Ok(self.buffer.drain(..n).collect())
    }
    fn write(&mut self, bytes: &[u8]) -> io::Result<()> {
        for part in bytes.chunks(MAX) {
            self.reply(b"WRTE", part)?;
            self.pump(true)?;
        }
        Ok(())
    }
    fn sync(&mut self, ipc: &UnixDatagram, stage: &mut File, home: &File) -> io::Result<()> {
        loop {
            let (cmd, n) = self.record()?;
            if &cmd == b"QUIT" {
                return Ok(());
            }
            check(n <= 1024)?;
            let req = String::from_utf8(self.take_bytes(n)?).map_err(|_| denied())?;
            match &cmd {
                b"STAT" => {
                    let meta = if matches!(req.as_str(), "/sdcard" | "/sdcard/") {
                        Some(home.metadata()?)
                    } else {
                        filename(&req)
                            .ok()
                            .and_then(|s| regular(home, s).ok())
                            .and_then(|f| f.metadata().ok())
                    };
                    let mut v = b"STAT".to_vec();
                    for n in meta.map_or([0; 3], |m| [m.mode(), m.len() as u32, m.mtime() as u32]) {
                        v.extend(n.to_le_bytes());
                    }
                    self.write(&v)?;
                }
                b"RECV" => {
                    let mut f = regular(home, filename(&req)?)?;
                    let mut buf = [0; 65536];
                    loop {
                        let n = f.read(&mut buf)?;
                        self.event(if n == 0 { b"DONE" } else { b"DATA" }, &buf[..n])?;
                        if n == 0 {
                            break;
                        }
                    }
                }
                b"SEND" => {
                    let (path, mode) = req.rsplit_once(',').ok_or_else(denied)?;
                    check(
                        mode.parse::<u32>()
                            .is_ok_and(|m| matches!(m & 0o170000, 0 | 0o100000)),
                    )?;
                    if path == "/sideload.zip.asc" {
                        check(stage.metadata()?.len() == 0)?;
                        self.upload(stage, 65536)?;
                        ipc.send(b"P")?;
                        consent(ipc)?;
                    } else {
                        let name = filename(path)?;
                        let mut f = super::temporary(std::path::Path::new("/"))?;
                        self.upload(&mut f, 1 << 30)?;
                        super::publish(&f, home, name)?;
                    }
                    self.event(b"OKAY", &[])?;
                }
                _ => return Err(denied()),
            }
        }
    }
    fn upload(&mut self, f: &mut File, limit: u64) -> io::Result<()> {
        let mut total = 0;
        loop {
            let (kind, n) = self.record()?;
            if &kind == b"DONE" {
                break;
            }
            total += n as u64;
            check(&kind == b"DATA" && (1..=65536).contains(&n) && total <= limit)?;
            space(f, n as u64)?;
            f.write_all(&self.take_bytes(n)?)?;
        }
        f.sync_all()
    }
    fn event(&mut self, cmd: &[u8; 4], bytes: &[u8]) -> io::Result<()> {
        let mut v = cmd.to_vec();
        v.extend((bytes.len() as u32).to_le_bytes());
        v.extend(bytes);
        self.write(&v)
    }
    fn record(&mut self) -> io::Result<([u8; 4], usize)> {
        let h = self.take_bytes(8)?;
        Ok((
            h[..4].try_into().unwrap(),
            u32::from_le_bytes(h[4..].try_into().unwrap()) as usize,
        ))
    }
    fn stage(&mut self, ipc: &UnixDatagram, temp: &mut File, p: &str) -> io::Result<()> {
        let (size, block) = parameters(p)?;
        // A separate tmpfs holds one pinned fastboot archive. The parent
        // reserved at least 2 GiB of free RAM in addition to this allocation.
        let ram = super::ram_stage(temp)?;
        if ram {
            check(super::accepted_size(size) && super::available() >= size + (2 << 30))?;
        } else {
            space(temp, size)?;
        }
        let mut done = 0u64;
        let mut progress = 0;
        while done < size {
            self.write(format!("{:08}", done / block).as_bytes())?;
            let n = (size - done).min(block);
            let data = self.take_bytes(n as usize)?;
            check(self.buffer.is_empty())?;
            if done == 0 {
                check(data.starts_with(b"PK\x03\x04"))?
            }
            temp.write_all(&data)?;
            done += n;
            if done >= progress || done == size {
                if !ram {
                    space(temp, size - done)?;
                }
                ipc.send(&[b'%', (done * 100 / size) as u8])?;
                progress = done + (16 << 20);
            }
        }
        temp.sync_all()?;
        ipc.send(b"P")?;
        consent(ipc)?;
        self.write(b"DONEDONE")
    }
    fn shell(&mut self, home: &File, command: &str, ipc: &UnixDatagram) -> io::Result<()> {
        let mut dir = String::new();
        if !command.is_empty() {
            let out = super::line(home, &mut dir, command, Some(ipc));
            return self.write(out.as_bytes());
        }
        let mut input = vec![];
        self.write(b"Uke Recovery - help\r\n$ ")?;
        loop {
            self.pump(false)?;
            let bytes = std::mem::take(&mut self.buffer);
            for c in bytes {
                if let Some(s) = super::edit(&mut input, c)? {
                    if s == "exit" {
                        return Ok(());
                    }
                    let out = super::line(home, &mut dir, &s, Some(ipc));
                    self.write(out.as_bytes())?;
                    self.write(b"$ ")?;
                }
            }
        }
    }
}

fn consent(ipc: &UnixDatagram) -> io::Result<()> {
    let mut v = [0; 8];
    check(ipc.recv(&mut v)? == 1 && v[0] == b'Y')
}
fn filename(path: &str) -> io::Result<&str> {
    let file = path.strip_prefix("/sdcard/").ok_or_else(denied)?;
    check(!file.starts_with('.') && file.len() <= 240 && crate::files::valid(file))?;
    Ok(file)
}
fn regular(home: &File, name: &str) -> io::Result<File> {
    let m = crate::files::open(home, name, crate::files::PATH)?.metadata()?;
    check(m.is_file() && m.nlink() == 1 && m.len() <= 1 << 30)?;
    let f = crate::files::open(home, name, 0o4000 | 0o400)?;
    let current = f.metadata()?;
    check((current.dev(), current.ino(), current.nlink()) == (m.dev(), m.ino(), 1))?;
    Ok(f)
}
fn parameters(arg: &str) -> io::Result<(u64, u64)> {
    let (a, b) = arg.split_once(':').ok_or_else(denied)?;
    let n = a.parse::<u64>().map_err(|_| denied())?;
    let block = b.parse::<u64>().map_err(|_| denied())?;
    check(
        (4..=16 << 30).contains(&n) && (4096..=65536).contains(&block) && block.is_power_of_two(),
    )?;
    Ok((n, block))
}

pub(super) fn run(
    input: impl Read,
    output: impl Write,
    ipc: UnixDatagram,
    keys: Vec<Key>,
    sideload: bool,
    mut temp: File,
    home: File,
) -> io::Result<()> {
    let mut link = Link {
        aligned: false,
        receive_limit: MAX,
        input,
        output,
        local: 0,
        remote: 0,
        buffer: vec![],
        closed: false,
    };
    ipc.set_read_timeout(Some(std::time::Duration::from_secs(90)))?;
    link.auth(&ipc, &keys, sideload)?;
    loop {
        let p = link.receive()?;
        // A host can enqueue sync QUIT before seeing CLSE after a failed
        // transfer. Discard late data only for the already closed stream.
        if p.cmd == *b"CLSE"
            || (p.cmd == *b"WRTE" && link.local != 0 && p.a == link.remote && p.b == link.local)
        {
            continue;
        }
        check(p.cmd == *b"OPEN" && p.a != 0 && p.b == 0 && p.data.len() <= 1024)?;
        let service = std::str::from_utf8(&p.data)
            .map_err(|_| denied())?
            .trim_end_matches('\0');
        let command = service.strip_prefix("shell:");
        let stage = service.strip_prefix("sideload-host:");
        if !(if sideload {
            stage.is_some()
        } else {
            command.is_some() || service == "sync:"
        }) {
            link.send(b"CLSE", 0, p.a, &[])?;
            continue;
        }
        link.remote = p.a;
        link.local = link.local.checked_add(1).ok_or_else(denied)?;
        link.closed = false;
        link.buffer.clear();
        link.reply(b"OKAY", &[])?;
        if let Some(p) = stage {
            let success = link.stage(&ipc, &mut temp, p);
            if success.is_err() {
                let _ = link.reply(b"WRTE", b"FAILFAIL");
            }
            let _ = link.reply(b"CLSE", &[]);
            success?;
            // Keep the status visible until local dismissal or disconnect.
            loop {
                let p = link.receive()?;
                if p.cmd == *b"OPEN" {
                    link.send(b"CLSE", 0, p.a, &[])?
                }
            }
        } else if let Some(command) = command {
            if link.shell(&home, command, &ipc).is_err() && !link.closed {
                return Err(denied());
            }
        } else if link.sync(&ipc, &mut temp, &home).is_err() && !link.closed {
            let _ = link.event(
                b"FAIL",
                b"Use /sdcard/new-file (1 GiB maximum, no overwrite)",
            );
        }
        link.reply(b"CLSE", &[])?;
    }
}

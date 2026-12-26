// SPDX-License-Identifier: MIT
//! One-way, bounded UFS reads from the authenticated USB supervisor. Neither
//! a block descriptor nor a path into the initramfs enters the Fedora view.
use super::*;
use crate::files::{
    self,
    crypto::{image, IMAGE_OVERHEAD},
    exchange_tools::{anonymous, commit, Digest},
};
use std::{
    io::Seek,
    os::unix::{
        fs::{FileExt, FileTypeExt},
        net::UnixStream,
    },
    sync::Mutex,
    time::Duration,
};

const UFS: &str = "/sys/devices/platform/soc/1d84000.ufshc";
const EXT: &str = ".ukeraw";

#[derive(Clone, Copy)]
struct Source {
    label: &'static str,
    part: u32,
    bytes: u64,
    magic: &'static [u8],
}
// Uke stock GPT indices and the physical boot cohort capacities. No
// fallback by size, caller-supplied offsets or device paths.
const SOURCES: [Source; 8] = [
    Source {
        label: "boot_a",
        part: 11,
        bytes: 96 << 20,
        magic: b"ANDROID!",
    },
    Source {
        label: "boot_b",
        part: 39,
        bytes: 96 << 20,
        magic: b"ANDROID!",
    },
    Source {
        label: "vendor_boot_a",
        part: 21,
        bytes: 96 << 20,
        magic: b"VNDRBOOT",
    },
    Source {
        label: "vendor_boot_b",
        part: 49,
        bytes: 96 << 20,
        magic: b"VNDRBOOT",
    },
    Source {
        label: "dtbo_a",
        part: 15,
        bytes: 24 << 20,
        magic: b"\xd7\xb7\xab\x1e",
    },
    Source {
        label: "dtbo_b",
        part: 43,
        bytes: 24 << 20,
        magic: b"\xd7\xb7\xab\x1e",
    },
    Source {
        label: "vbmeta_a",
        part: 14,
        bytes: 128 << 10,
        magic: b"AVB0",
    },
    Source {
        label: "vbmeta_b",
        part: 42,
        bytes: 128 << 10,
        magic: b"AVB0",
    },
];

fn index(label: &str) -> io::Result<usize> {
    SOURCES
        .iter()
        .position(|s| s.label == label)
        .ok_or_else(deny)
}
fn dev_id(number: u64) -> String {
    format!(
        "{}:{}",
        (number >> 8) & 4095,
        (number & 255) | ((number >> 12) & 0xfff00)
    )
}
fn number(dir: &Path, name: &str) -> io::Result<u64> {
    fs::read_to_string(dir.join(name))?
        .trim()
        .parse()
        .map_err(|_| invalid())
}
fn idle(node: &Path, id: &str) -> io::Result<()> {
    ensure(
        fs::read_dir(node.join("holders"))?.next().is_none()
            && !fs::read_to_string("/proc/self/mountinfo")?
                .lines()
                .any(|l| l.split_whitespace().nth(2) == Some(id)),
    )
}
fn geometry(
    src: Source,
    start: u64,
    len: u64,
    capacity: u64,
    other: &[(u64, u64)],
) -> io::Result<()> {
    let end = start.checked_add(len).ok_or_else(deny)?;
    ensure(start > 0 && start % 8 == 0 && len == src.bytes / 512 && end <= capacity)?;
    for &(offset, size) in other {
        let last = offset.checked_add(size).ok_or_else(deny)?;
        ensure(size > 0 && last <= capacity && (offset >= end || last <= start))?;
    }
    Ok(())
}
#[derive(PartialEq)]
struct Node {
    name: String,
    dev: u64,
    seq: u64,
    start: u64,
    writes: [u64; 4],
}

// Complete write/discard counts and sectors must be stable even if another
// process had a nonexclusive raw writer open before the exclusive claim.
fn activity(stats: &str) -> io::Result<[u64; 4]> {
    let fields = stats
        .split_ascii_whitespace()
        .map(str::parse::<u64>)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| invalid())?;
    ensure(fields.len() >= 15 && fields[8] == 0)?;
    Ok([fields[4], fields[6], fields[11], fields[13]])
}

fn identify(src: Source) -> io::Result<Node> {
    let controller = Path::new(UFS);
    let board = fs::read_to_string("/sys/firmware/devicetree/base/compatible")?;
    ensure(
        ["xiaomi,uke", "qcom,sm7675"]
            .iter()
            .all(|item| board.split('\0').any(|v| v == *item))
            && controller.join("driver").canonicalize()?
                == Path::new("/sys/bus/platform/drivers/ufshcd-qcom"),
    )?;
    let mut found = None;
    for (i, item) in fs::read_dir("/sys/class/block")?.enumerate() {
        ensure(i < 1024)?;
        let path = item?.path();
        let event = fs::read_to_string(path.join("uevent"))?;
        let field = |key: &str| event.lines().find_map(|s| s.strip_prefix(key));
        if field("PARTNAME=") != Some(src.label) {
            continue;
        }
        let node = path.canonicalize()?;
        let disk = node.parent().ok_or_else(deny)?;
        let parent = disk.file_name().and_then(|v| v.to_str()).ok_or_else(deny)?;
        let name = format!("{parent}{}", src.part);
        let part = src.part.to_string();
        ensure(
            found.is_none()
                && node.starts_with(controller)
                && parent
                    .strip_prefix("sd")
                    .is_some_and(|v| !v.is_empty() && v.bytes().all(|b| b.is_ascii_lowercase()))
                && disk == Path::new("/sys/block").join(parent).canonicalize()?
                && node.file_name() == path.file_name()
                && path.file_name() == Some(name.as_ref())
                && field("DEVNAME=") == Some(&name)
                && field("DEVTYPE=") == Some("partition")
                && field("PARTN=") == Some(&part)
                && number(&node, "partition")? == src.part as u64
                && number(disk, "queue/logical_block_size")? == 4096,
        )?;
        let metadata = Path::new("/dev").join(&name).symlink_metadata()?;
        let dev = metadata.rdev();
        let id = dev_id(dev);
        ensure(
            metadata.file_type().is_block_device()
                && fs::read_to_string(node.join("dev"))?.trim() == id
                && Path::new("/sys/dev/block").join(&id).canonicalize()? == node,
        )?;
        idle(&node, &id)?;
        idle(disk, fs::read_to_string(disk.join("dev"))?.trim())?;
        let start = number(&node, "start")?;
        let seq = number(disk, "diskseq")?;
        ensure(seq > 0 && number(disk, "queue/iostats")? == 1)?;
        let mut other = vec![];
        for entry in fs::read_dir(disk)? {
            let entry = entry?;
            let p = entry.path();
            if p != node && entry.file_type()?.is_dir() && p.join("partition").try_exists()? {
                other.push((number(&p, "start")?, number(&p, "size")?));
            }
        }
        geometry(
            src,
            start,
            number(&node, "size")?,
            number(disk, "size")?,
            &other,
        )?;
        found = Some(Node {
            name,
            dev,
            seq,
            start,
            writes: activity(&fs::read_to_string(node.join("stat"))?)?,
        });
    }
    found.ok_or_else(deny)
}

fn source(src: Source) -> io::Result<(Node, File)> {
    unsafe extern "C" {
        fn ioctl(fd: i32, req: usize, ...) -> i32;
    }
    let node = identify(src)?;
    // O_RDONLY | O_EXCL. Linux rejects a mount, swap or device mapper
    // claim in any namespace. openat2 also forbids symlinks and mount hops.
    let f = files::open(&File::open("/dev")?, &node.name, 0o200)?;
    let m = f.metadata()?;
    let (mut bytes, mut seq, mut sector) = (0u64, 0u64, 0u32);
    let fd = f.as_raw_fd();
    ensure(
        m.file_type().is_block_device()
            && m.rdev() == node.dev
            && unsafe {
                ioctl(fd, 0x80081272, &mut bytes) == 0
                    && ioctl(fd, 0x80081280, &mut seq) == 0
                    && ioctl(fd, 0x1268, &mut sector) == 0
            }
            && (bytes, seq, sector) == (src.bytes, node.seq, 4096)
            && identify(src)? == node,
    )?;
    let mut header = [0; 8];
    f.read_exact_at(&mut header, 0)?;
    ensure(header.starts_with(src.magic))?;
    Ok((node, f))
}

static SUPERVISOR: Mutex<Option<UnixStream>> = Mutex::new(None);
pub(crate) fn raw_attach(socket: UnixStream) -> io::Result<()> {
    socket.set_read_timeout(Some(Duration::from_secs(60)))?;
    *SUPERVISOR.lock().map_err(|_| deny())? = Some(socket);
    Ok(())
}

fn byte(socket: &mut UnixStream) -> io::Result<u8> {
    let mut b = [0];
    socket.read_exact(&mut b)?;
    Ok(b[0])
}
pub(crate) fn raw_serve(mut socket: UnixStream) {
    // Consume the existing parent-death handshake before accepting requests.
    if !matches!(byte(&mut socket), Ok(1))
        || socket
            .set_write_timeout(Some(Duration::from_secs(60)))
            .is_err()
    {
        return;
    }
    while let Ok(n) = byte(&mut socket) {
        let Some(&src) = SOURCES.get(n as usize) else {
            return;
        };
        let Ok((node, mut input)) = source(src) else {
            if socket.write_all(&[0]).is_err() {
                return;
            }
            continue;
        };
        let mut stream = Read::by_ref(&mut input).take(src.bytes);
        if socket.write_all(&[1]).is_err()
            || !matches!(io::copy(&mut stream,&mut socket), Ok(n) if n==src.bytes)
            || !matches!(identify(src), Ok(current) if current==node)
            || socket.write_all(&[1]).is_err()
        {
            return;
        }
    }
}

// Use ext4 so incomplete ciphertext and unauthenticated plaintext never
// acquire directory entries. The private mount is made by ramnet::view.
fn destination() -> io::Result<File> {
    ensure(mount(USB)? == "ext4" && Path::new(USB).canonicalize()? == Path::new(USB))?;
    let dir = File::open(USB)?;
    let node = Path::new("/sys/dev/block")
        .join(dev_id(dir.metadata()?.dev()))
        .canonicalize()?;
    ensure(
        node.join("partition").is_file()
            && !node.starts_with(UFS)
            && node.ancestors().any(|p| {
                p.join("subsystem")
                    .canonicalize()
                    .is_ok_and(|s| s == Path::new("/sys/bus/usb"))
            }),
    )?;
    Ok(dir)
}
fn parse(name: &str) -> io::Result<Source> {
    let (label, id) = name.split_once('-').ok_or_else(invalid)?;
    ensure(key_id(id) && !id.bytes().any(|c| c.is_ascii_uppercase()))?;
    Ok(SOURCES[index(label)?])
}
fn open_image(dir: &File, name: &str) -> io::Result<File> {
    let src = parse(name)?;
    let f = files::open(dir, &format!("{name}{EXT}"), files::PATH)?;
    let m = f.metadata()?;
    ensure(m.is_file() && m.nlink() == 1 && m.len() == src.bytes + IMAGE_OVERHEAD)?;
    File::open(format!("/proc/self/fd/{}", f.as_raw_fd()))
}
fn list(dir: &File) -> io::Result<String> {
    let mut rows = vec![];
    for (i, entry) in fs::read_dir(format!("/proc/self/fd/{}", dir.as_raw_fd()))?.enumerate() {
        ensure(i < 32768)?;
        let file = entry?.file_name();
        let Some(name) = file.to_str().and_then(|n| n.strip_suffix(EXT)) else {
            continue;
        };
        let Ok(src) = parse(name) else { continue };
        if let Ok(f) = open_image(dir, name) {
            ensure(rows.len() < 256)?;
            rows.push((f.metadata()?.mtime(), format!("{name}\t{}", src.bytes)));
        }
    }
    rows.sort_unstable();
    Ok(rows
        .into_iter()
        .rev()
        .map(|r| r.1)
        .collect::<Vec<_>>()
        .join("\n"))
}
struct Hashed<T>(T, Digest);
impl<T: Read> Read for Hashed<T> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.0.read(buf)?;
        self.1.update(&buf[..n])?;
        Ok(n)
    }
}
impl<T: Write> Write for Hashed<T> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = self.0.write(buf)?;
        self.1.update(&buf[..n])?;
        Ok(n)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}
fn verify(f: &mut File, name: &str, key: &str, out: &mut dyn Write) -> io::Result<String> {
    let src = parse(name)?;
    ensure(f.metadata()?.len() == src.bytes + IMAGE_OVERHEAD)?;
    f.rewind()?;
    let mut target = Hashed(out, Digest::new()?);
    image(f, &mut target, key, name, src.bytes, false)?;
    ensure(f.read(&mut [0])? == 0)?;
    target.1.finish()
}
fn finish(f: &File, dir: &File, leaf: &str, hash: &str) -> io::Result<String> {
    commit(f, dir, &CString::new(leaf).map_err(|_| invalid())?)?;
    Ok(format!("{leaf}\nSHA-256 {hash}"))
}

fn backup(
    dir: &File,
    name: &str,
    key: &str,
    socket: &mut Option<UnixStream>,
) -> io::Result<String> {
    let src = parse(name)?;
    let mut file = anonymous(dir)?;
    // A short read, disconnect or I/O failure invalidates this stream.
    // Never treat leftover image bytes as a subsequent status.
    let mut link = socket.take().ok_or_else(deny)?;
    link.write_all(&[index(src.label)? as u8])?;
    if byte(&mut link)? != 1 {
        *socket = Some(link);
        return Err(deny());
    }
    let mut input = Hashed(&mut link, Digest::new()?);
    image(&mut input, &mut file, key, name, src.bytes, true)?;
    let hash = input.1.finish()?;
    ensure(byte(&mut link)? == 1)?;
    *socket = Some(link);
    file.sync_all()?;
    ensure(verify(&mut file, name, key, &mut io::sink())? == hash)?;
    finish(&file, dir, &format!("{name}{EXT}"), &hash)
}

fn read_backup(dir: &File, name: &str, key: &str, export: bool) -> io::Result<String> {
    let mut file = open_image(dir, name)?;
    let hash = verify(&mut file, name, key, &mut io::sink())?;
    if !export {
        return Ok(format!("{name}{EXT}\nSHA-256 {hash}"));
    }
    let mut out = anonymous(dir)?;
    ensure(verify(&mut file, name, key, &mut out)? == hash)?;
    out.sync_all()?;
    out.rewind()?;
    let mut check = Hashed(out, Digest::new()?);
    ensure(
        io::copy(&mut check, &mut io::sink())? == parse(name)?.bytes && check.1.finish()? == hash,
    )?;
    finish(&check.0, dir, &format!("{name}.img"), &hash)
}
pub(super) fn request(arg: &str) -> io::Result<String> {
    if arg == "list" {
        return list(&destination()?);
    }
    let mut fields = arg.splitn(3, '|');
    let op = fields.next().ok_or_else(invalid)?;
    let item = fields.next().ok_or_else(invalid)?;
    let key = fields.next().ok_or_else(invalid)?;
    validate_key(key)?;
    let src = match op {
        "backup" => SOURCES[index(item)?],
        "verify" | "export" => parse(item)?,
        _ => return Err(invalid()),
    };
    let dir = destination()?;
    crate::maintenance::resources()?;
    if op != "verify" {
        // files::space already reserves 1 GiB and 1024 inodes.
        files::space(&dir, src.bytes + IMAGE_OVERHEAD + (1 << 30), 1)
            .map_err(|_| io::ErrorKind::StorageFull)?;
    }
    if op == "backup" {
        let mut socket = SUPERVISOR.lock().map_err(|_| deny())?;
        backup(&dir, &format!("{item}-{}", uuid()?), key, &mut socket)
    } else {
        read_backup(&dir, item, key, op == "export")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const NAME: &str = "vbmeta_a-0448d56c-0a4c-4b7f-9eaa-0ee503860f3e";
    const KEY: &str = "fixture key | example";

    #[test]
    fn fixed_sources_and_nonoverlap() {
        for bad in [
            "boot",
            "/dev/sde11",
            "boot_c",
            "recovery_a",
            "persist",
            "super",
            "linux",
            "userdata",
            "metadata",
            "frp",
            "modemst1",
            "keystore",
            "vbmeta_system_a",
        ] {
            assert!(index(bad).is_err());
            assert!(request(&format!("backup|{bad}|{KEY}")).is_err());
        }
        for bad in [
            "flash",
            "restore",
            "write",
            "verify|../x",
            "backup|../x",
            "backup|boot_a|short",
        ] {
            assert!(request(bad).is_err());
        }
        for src in SOURCES {
            assert_eq!(
                parse(&format!("{}-{}", src.label, &NAME[9..]))
                    .unwrap()
                    .bytes,
                src.bytes
            );
            let count = src.bytes / 512;
            let end = 2048 + count;
            assert!(geometry(src, 2048, count, end + 8, &[(8, 2040), (end, 8)]).is_ok());
            for other in [
                (2047, 2),
                (end - 1, 2),
                (u64::MAX, 1),
                (8, 0),
                (2048, count),
            ] {
                assert!(geometry(src, 2048, count, end + 8, &[other]).is_err());
            }
            assert!(geometry(src, 2048, count, end - 1, &[]).is_err());
            assert!(geometry(src, 2048, count - 8, end, &[]).is_err());
            assert!(geometry(src, 1, count, end, &[]).is_err());
        }
    }

    #[test]
    fn in_flight_or_malformed_statistics_are_refused() {
        let sample = "0 0 0 0 2 0 16 0 0 0 0 4 0 32 0";
        assert_eq!(activity(sample).unwrap(), [2, 16, 4, 32]);
        assert!(activity("0 0 0 0 2 0 16 0 1 0 0 4 0 32 0").is_err());
        assert!(activity("0 0 0 0 2 0 16 0").is_err());
        assert!(activity("0 0 0 0 2 0 16 0 ? 0 0 4 0 32 0").is_err());
    }

    #[test]
    fn short_stream_never_publishes_or_reuses_framing() {
        let path = std::env::temp_dir().join(format!("uke-short-{}", uuid().unwrap()));
        fs::DirBuilder::new().mode(0o700).create(&path).unwrap();
        let _clean = Staged(path.clone());
        let dir = File::open(&path).unwrap();
        let (mut server, client) = UnixStream::pair().unwrap();
        server.write_all(&[1, 0, 1, 0]).unwrap();
        server.shutdown(std::net::Shutdown::Write).unwrap();
        let mut socket = Some(client);
        assert!(backup(&dir, NAME, KEY, &mut socket).is_err());
        assert!(socket.is_none());
        assert_eq!(fs::read_dir(path).unwrap().count(), 0);
    }

    #[test]
    fn deny_unknown_stream_command() {
        let (server, mut child) = UnixStream::pair().unwrap();
        child.write_all(&[1, 255]).unwrap();
        raw_serve(server);
        assert!(byte(&mut child).is_err());
    }

    #[test]
    fn encrypted_stream_verifies_and_exports_to_new_inode() {
        let path = std::env::temp_dir().join(format!("uke-raw-{}", uuid().unwrap()));
        fs::DirBuilder::new().mode(0o700).create(&path).unwrap();
        let _clean = Staged(path.clone());
        let dir = File::open(&path).unwrap();
        let archive = path.join(format!("{NAME}{EXT}"));
        let output = path.join(format!("{NAME}.img"));
        let data = vec![0xa5; 128 << 10];
        let payload = data.clone();
        let (mut server, client) = UnixStream::pair().unwrap();
        let mut link = Some(client);
        let worker = std::thread::spawn(move || {
            for code in [0, 1] {
                assert_eq!(byte(&mut server).unwrap(), 6);
                server.write_all(&[code]).unwrap();
            }
            server.write_all(&payload).unwrap();
            server.write_all(&[1]).unwrap();
        });
        assert!(backup(&dir, NAME, KEY, &mut link).is_err());
        assert!(!archive.exists());
        let receipt = backup(&dir, NAME, KEY, &mut link).unwrap();
        worker.join().unwrap();
        assert_eq!(list(&dir).unwrap(), format!("{NAME}\t131072"));
        assert_eq!(archive.metadata().unwrap().mode() & 0o777, 0o600);
        assert_eq!(read_backup(&dir, NAME, KEY, false).unwrap(), receipt);
        assert!(read_backup(&dir, NAME, "wrong key for test", true).is_err());
        assert!(!output.exists());
        let other = NAME.replace("vbmeta_a", "vbmeta_b");
        let alias = path.join(format!("{other}{EXT}"));
        std::os::unix::fs::symlink(&archive, &alias).unwrap();
        assert!(open_image(&dir, &other).is_err());
        fs::remove_file(&alias).unwrap();
        fs::rename(&archive, &alias).unwrap();
        assert!(read_backup(&dir, &other, KEY, true).is_err());
        fs::rename(&alias, &archive).unwrap();
        read_backup(&dir, NAME, KEY, true).unwrap();
        assert_eq!(fs::read(&output).unwrap(), data);
        fs::write(&output, b"keep").unwrap();
        assert!(read_backup(&dir, NAME, KEY, true).is_err());
        assert_eq!(fs::read(&output).unwrap(), b"keep");
        fs::remove_file(&output).unwrap();
        let mut damaged = fs::read(&archive).unwrap();
        damaged[500] ^= 1;
        fs::write(&archive, &damaged).unwrap();
        assert!(read_backup(&dir, NAME, KEY, true).is_err());
        assert!(!output.exists());
        fs::write(&archive, &damaged[..100]).unwrap();
        assert!(open_image(&dir, NAME).is_err());
        assert!(list(&dir).unwrap().is_empty());
    }
}

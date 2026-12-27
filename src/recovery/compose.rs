// SPDX-License-Identifier: MIT
//! Compose an independent Uke Recovery carrier.
//!
//! For selectors accepting a composed image, the carrier has two zstd frames behind a
//! kernel-less Android v4 header:
//!   1. the runtime archive built with this package (application, libraries,
//!      tools, font and module list), independent of the kernel;
//!   2. an archive made on the device from the target kernel's own module
//!      closure and the installed touch and Wi-Fi firmware.
//! The kernel unpacks both frames in order. Nothing here writes a partition.
use std::{
    collections::BTreeSet,
    fs::{self, File},
    io::{self, Read, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

pub(crate) const PAGE: usize = 4096;
pub(crate) const CAPACITY: usize = 100 * 1024 * 1024;
const ZSTD: [u8; 4] = [0x28, 0xb5, 0x2f, 0xfd];
pub(crate) const RUNTIME: &str = "/usr/share/uke-recovery/runtime.cpio.zst";
const MODULE_LISTS: [&str; 2] = ["/usr/share/uke-recovery/modules", "/usr/share/uke-recovery/network-modules"];
pub(crate) const FIRMWARE: [&str; 17] = [
    "qcom/uke/touch/csot/normal.bin",
    "qcom/uke/touch/tm/normal.bin",
    "qca6750/wpss.mdt",
    "qca6750/wpss.b00",
    "qca6750/wpss.b01",
    "qca6750/wpss.b02",
    "qca6750/wpss.b03",
    "qca6750/wpss.b04",
    "qca6750/wpss.b05",
    "qca6750/wpss.b06",
    "qca6750/wpss.b07",
    "qca6750/wpss.b08",
    "qca6750/wpss.b09",
    "qca6750/wpss.b10",
    "qca6750/wpss.b12",
    "ath11k/WCN6750/hw1.0/board.bin",
    "ath11k/WCN6750/hw1.0/regdb.bin",
];

fn invalid(what: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, what.to_string())
}

/// newc writer. Owners are root; times are zero for a reproducible archive.
#[derive(Default)]
pub(crate) struct Newc {
    out: Vec<u8>,
    ino: u32,
}

impl Newc {
    fn header(&mut self, name: &str, mode: u32, size: usize, rdev: (u32, u32), nlink: u32) {
        self.ino += 1;
        let fields = [
            self.ino, mode, 0, 0, nlink, 0, size as u32, 0, 0, rdev.0, rdev.1, name.len() as u32 + 1, 0,
        ];
        self.out.extend_from_slice(b"070701");
        for f in fields {
            self.out.extend_from_slice(format!("{f:08x}").as_bytes());
        }
        self.out.extend_from_slice(name.as_bytes());
        self.out.push(0);
        self.pad();
    }
    fn pad(&mut self) {
        while self.out.len() % 4 != 0 {
            self.out.push(0);
        }
    }
    pub(crate) fn dir(&mut self, name: &str, perm: u32) {
        self.header(name, 0o040000 | perm, 0, (0, 0), 2);
    }
    pub(crate) fn file(&mut self, name: &str, perm: u32, data: &[u8]) {
        self.header(name, 0o100000 | perm, data.len(), (0, 0), 1);
        self.out.extend_from_slice(data);
        self.pad();
    }
    pub(crate) fn symlink(&mut self, name: &str, target: &str) {
        self.header(name, 0o120777, target.len(), (0, 0), 1);
        self.out.extend_from_slice(target.as_bytes());
        self.pad();
    }
    pub(crate) fn char_device(&mut self, name: &str, perm: u32, major: u32, minor: u32) {
        self.header(name, 0o020000 | perm, 0, (major, minor), 1);
    }
    pub(crate) fn finish(mut self) -> Vec<u8> {
        self.ino = 0;
        self.header("TRAILER!!!", 0, 0, (0, 0), 1);
        self.out
    }
}

/// Add a directory tree in sorted order, as root, without following links.
fn add_tree(archive: &mut Newc, root: &Path, rel: &Path) -> io::Result<()> {
    let mut names: Vec<_> = fs::read_dir(root.join(rel))?
        .map(|e| e.map(|e| e.file_name()))
        .collect::<io::Result<_>>()?;
    names.sort();
    for name in names {
        let rel = rel.join(&name);
        let path = root.join(&rel);
        let text = rel.to_str().ok_or_else(|| invalid("non-UTF-8 path"))?;
        let m = fs::symlink_metadata(&path)?;
        let perm = m.permissions().mode() & 0o7777;
        if m.file_type().is_symlink() {
            let target = fs::read_link(&path)?;
            archive.symlink(text, target.to_str().ok_or_else(|| invalid("non-UTF-8 link"))?);
        } else if m.is_dir() {
            archive.dir(text, perm);
            add_tree(archive, root, &rel)?;
        } else if m.is_file() {
            archive.file(text, perm, &fs::read(&path)?);
        } else {
            return Err(invalid("unsupported file type in Recovery tree"));
        }
    }
    Ok(())
}

fn zstd(data: &[u8], level: &str) -> io::Result<Vec<u8>> {
    let out = filter(&["-q", "-c", level, "-T1"], data)?;
    if !out.starts_with(&ZSTD) {
        return Err(invalid("zstd failed"));
    }
    Ok(out)
}

fn filter(args: &[&str], data: &[u8]) -> io::Result<Vec<u8>> {
    let mut child = Command::new("/usr/bin/zstd")
        .env_clear()
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut input = child.stdin.take().unwrap();
    let data = data.to_vec();
    let feeder = std::thread::spawn(move || input.write_all(&data));
    let mut out = Vec::new();
    let limit=256*1024*1024;
    let read=child.stdout.take().unwrap().take(limit+1).read_to_end(&mut out);
    let fed=feeder.join();
    let status=child.wait()?;
    read?;
    fed.map_err(|_| invalid("zstd input failed"))??;
    if !status.success() || out.len() as u64>limit {
        return Err(invalid("zstd failed"));
    }
    Ok(out)
}

pub(crate) fn unzstd(data: &[u8]) -> io::Result<Vec<u8>> {
    filter(&["-q", "-d", "-c", "--memory=64MB"], data)
}

/// Build time: the kernel-independent runtime archive, console node first.
pub(crate) fn runtime_archive(tree: &Path, out: &Path) -> io::Result<()> {
    let mut a = Newc::default();
    a.dir("dev", 0o755);
    a.char_device("dev/console", 0o600, 5, 1);
    add_tree(&mut a, tree, Path::new(""))?;
    let bytes = zstd(&a.finish(), "-19")?;
    write_new(out, &bytes)
}

fn write_new(out: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut f = fs::OpenOptions::new().write(true).create_new(true).open(out)?;
    f.write_all(bytes)?;
    f.sync_all()
}

/// Android v4 header with no kernel, as the stock dedicated recovery uses.
pub(crate) fn header(ramdisk: usize) -> io::Result<Vec<u8>> {
    if ramdisk == 0 || ramdisk > CAPACITY - PAGE {
        return Err(invalid("Recovery archive does not fit the partition"));
    }
    let mut h = vec![0u8; PAGE];
    h[..8].copy_from_slice(b"ANDROID!");
    h[12..16].copy_from_slice(&(ramdisk as u32).to_le_bytes());
    h[20..24].copy_from_slice(&1584u32.to_le_bytes());
    h[40..44].copy_from_slice(&4u32.to_le_bytes());
    Ok(h)
}

fn kmod(args: &[&str]) -> io::Result<String> {
    let out = Command::new(args[0]).env_clear().args(&args[1..]).output()?;
    if !out.status.success() {
        return Err(invalid(&format!("{} failed", args[0])));
    }
    String::from_utf8(out.stdout).map_err(|_| invalid("non-UTF-8 kmod output"))
}

fn valid_release(release: &str) -> bool {
    !release.is_empty()
        && release.len() < 64
        && release.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-+".contains(&b))
}

/// The module files Recovery requests, with their dependencies, for one
/// installed kernel. Every file must be signed for exactly that release.
fn module_closure(release: &str, base: &Path) -> io::Result<BTreeSet<PathBuf>> {
    let tree = base.join("usr/lib/modules").join(release);
    // modprobe looks in <dirname>/lib/modules.
    let usr = base.join("usr");
    let mut files = BTreeSet::new();
    for list in MODULE_LISTS {
        for name in fs::read_to_string(base.join(list.trim_start_matches('/')))?.lines() {
            let name = name.trim();
            if name.is_empty() {
                continue;
            }
            let deps = kmod(&[
                "/usr/bin/modprobe",
                "--dirname",
                usr.to_str().unwrap(),
                "--set-version",
                release,
                "--show-depends",
                name,
            ])?;
            for line in deps.lines() {
                let mut words = line.split_whitespace();
                if words.next() != Some("insmod") {
                    continue;
                }
                let path = PathBuf::from(words.next().ok_or_else(|| invalid("bad modprobe line"))?);
                let real = path.canonicalize()?;
                if !real.starts_with(tree.canonicalize()?) {
                    return Err(invalid("module outside the target kernel"));
                }
                files.insert(real);
            }
        }
    }
    if files.is_empty() {
        return Err(invalid("no Recovery modules resolved"));
    }
    for path in &files {
        let p = path.to_str().unwrap();
        let magic = kmod(&["/usr/bin/modinfo", "-F", "vermagic", p])?;
        let signer = kmod(&["/usr/bin/modinfo", "-F", "signer", p])?;
        if !magic.starts_with(&format!("{release} ")) || signer.trim().is_empty() {
            return Err(invalid("module not signed for the target kernel"));
        }
    }
    Ok(files)
}

/// Device time: the kernel-specific archive for `release` from `base`
/// (`/` on the tablet). Module paths keep their place under lib/modules.
pub(crate) fn kernel_archive(release: &str, base: &Path, work: &Path) -> io::Result<Vec<u8>> {
    if !valid_release(release) {
        return Err(invalid("invalid kernel release"));
    }
    let tree = base.join("usr/lib/modules").join(release);
    let stage = work.join("root");
    let target = stage.join("lib/modules").join(release);
    fs::create_dir_all(&target)?;
    for path in module_closure(release, base)? {
        let rel = path.strip_prefix(tree.canonicalize()?).map_err(|_| invalid("module path"))?;
        let mut dest = target.join(rel);
        fs::create_dir_all(dest.parent().unwrap())?;
        // Store plain .ko as the paired carrier does: the kernel has no
        // module decompression and the archive is compressed already.
        if dest.extension().is_some_and(|e| e == "zst") {
            dest.set_extension("");
            fs::write(&dest, unzstd(&fs::read(&path)?)?)?;
        } else {
            fs::copy(&path, &dest)?;
        }
    }
    for meta in ["modules.order", "modules.builtin", "modules.builtin.modinfo"] {
        fs::copy(tree.join(meta), target.join(meta))?;
    }
    let map = tree.join("System.map");
    let mut depmod = vec!["/usr/bin/depmod", "-b", stage.to_str().unwrap()];
    let map_text = map.to_str().unwrap().to_owned();
    if map.is_file() {
        depmod.extend(["-e", "-F", &map_text]);
    }
    depmod.push(release);
    kmod(&depmod)?;
    let firmware = base.join("usr/lib/firmware");
    for rel in &FIRMWARE {
        let source = firmware.join(rel);
        let m = fs::metadata(&source).map_err(|_| invalid(&format!("firmware missing: {rel}")))?;
        if !m.is_file() || m.len() == 0 {
            return Err(invalid(&format!("firmware missing: {rel}")));
        }
        let dest = stage.join("lib/firmware").join(rel);
        fs::create_dir_all(dest.parent().unwrap())?;
        fs::copy(&source, &dest)?;
    }
    let mut a = Newc::default();
    a.dir("lib", 0o755);
    add_tree(&mut a, &stage, Path::new("lib"))?;
    zstd(&a.finish(), "-5")
}

/// A complete carrier for one kernel release, written to `out` (new file).
pub(crate) fn compose(release: &str, base: &Path, out: &Path) -> io::Result<()> {
    let mut runtime = Vec::new();
    File::open(base.join(RUNTIME.trim_start_matches('/')))?.read_to_end(&mut runtime)?;
    if !runtime.starts_with(&ZSTD) {
        return Err(invalid("Recovery runtime archive is not zstd"));
    }
    let work = out.with_extension("work");
    fs::create_dir(&work)?;
    fs::set_permissions(&work, fs::Permissions::from_mode(0o700))?;
    let result = kernel_archive(release, base, &work);
    let _ = fs::remove_dir_all(&work);
    let kernel = result?;
    let mut carrier = header(runtime.len() + kernel.len())?;
    carrier.extend_from_slice(&runtime);
    carrier.extend_from_slice(&kernel);
    carrier.resize(carrier.len().next_multiple_of(PAGE), 0);
    if carrier.len() > CAPACITY || archive_bytes(&carrier) != Some(runtime.len() + kernel.len()) {
        return Err(invalid("Recovery carrier does not fit the partition"));
    }
    write_new(out, &carrier)
}

/// Length of the zstd archive in a carrier, from its header.
pub(crate) fn archive_bytes(carrier: &[u8]) -> Option<usize> {
    if carrier.len() < PAGE || !carrier.starts_with(b"ANDROID!") {
        return None;
    }
    let field = |at: usize| u32::from_le_bytes(carrier[at..at + 4].try_into().unwrap()) as usize;
    let n = field(12);
    (field(8) == 0 && field(20) == 1584 && field(40) == 4 && n > 0 && PAGE + n <= carrier.len()
        && carrier[PAGE..PAGE + 4] == ZSTD)
        .then_some(n)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn newc_matches_cpio_and_header_matches_the_stock_layout() {
        let mut a = Newc::default();
        a.dir("dev", 0o755);
        a.char_device("dev/console", 0o600, 5, 1);
        a.dir("lib", 0o755);
        a.file("lib/x", 0o644, b"hello");
        a.symlink("usr", "lib");
        let bytes = a.finish();
        let dir = std::env::temp_dir().join(format!("uke-newc-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        let mut cpio = Command::new("cpio")
            .args(["-t", "-v", "--quiet"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        cpio.stdin.take().unwrap().write_all(&bytes).unwrap();
        let out = cpio.wait_with_output().unwrap();
        assert!(out.status.success());
        let text = String::from_utf8_lossy(&out.stdout);
        for want in ["dev/console", "lib/x", "usr -> lib", "crw-------"] {
            assert!(text.contains(want), "{want} missing in {text}");
        }
        let h = header(1000).unwrap();
        assert_eq!(&h[..8], b"ANDROID!");
        assert_eq!(h.len(), PAGE);
        let mut c = h.clone();
        c.extend_from_slice(&ZSTD);
        c.resize(PAGE + 1000, 0);
        assert_eq!(archive_bytes(&c), Some(1000));
        assert!(header(0).is_err() && header(CAPACITY).is_err());
    }

    // Host check against an extracted kernel package:
    // UKE_COMPOSE_BASE=<root> UKE_COMPOSE_RELEASE=<release> UKE_COMPOSE_OUT=<new file>
    #[test]
    #[ignore]
    fn compose_from_an_extracted_kernel() {
        let base = PathBuf::from(std::env::var("UKE_COMPOSE_BASE").unwrap());
        let release = std::env::var("UKE_COMPOSE_RELEASE").unwrap();
        let out = PathBuf::from(std::env::var("UKE_COMPOSE_OUT").unwrap());
        compose(&release, &base, &out).unwrap();
        let carrier = fs::read(&out).unwrap();
        assert!(archive_bytes(&carrier).is_some());
    }

    #[test]
    fn release_names_are_plain() {
        assert!(valid_release("7.4.0-10-unstable"));
        assert!(!valid_release("../x") && !valid_release("") && !valid_release("a b"));
    }
}

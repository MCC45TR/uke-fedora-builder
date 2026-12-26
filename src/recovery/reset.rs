// SPDX-License-Identifier: MIT
// Offline Fedora reset bundles. The signer supplies a clean system snapshot
// at the installed update level. Never trust an image-provided executable.
use super::{mount_fs, read, umount};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};
fn refused() -> io::Error {
    io::ErrorKind::InvalidData.into()
}
fn need(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(refused())
    }
}
fn tool(name: &str) -> Command {
    let mut c = Command::new(if cfg!(test) {
        format!("/usr/bin/{name}")
    } else {
        format!("/bin/{name}")
    });
    c.env_clear()
        .env("PATH", if cfg!(test) { "/usr/bin" } else { "/bin" })
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    c
}
fn regular(path: &Path, max: u64) -> io::Result<File> {
    let m = path.symlink_metadata()?;
    need(m.is_file() && m.len() > 0 && m.len() <= max)?;
    OpenOptions::new()
        .read(true)
        .custom_flags(0x20000)
        .open(path)
}
fn copy_exact(src: &mut impl Read, path: &Path, size: u64) -> io::Result<()> {
    let mut dst = OpenOptions::new()
        .create_new(true)
        .mode(0o600)
        .write(true)
        .open(path)?;
    need(io::copy(&mut src.take(size), &mut dst)? == size)?;
    dst.sync_all()
}
pub(super) fn digest(path: &Path) -> io::Result<String> {
    let out = tool("sha256sum")
        .arg(path)
        .stdout(Stdio::piped())
        .output()?;
    need(out.status.success())?;
    Ok(String::from_utf8(out.stdout)
        .map_err(|_| refused())?
        .split_whitespace()
        .next()
        .ok_or_else(refused)?
        .to_string())
}
struct Bundle {
    bytes: u64,
    unpacked: u64,
    hash: String,
}
// A PC stream and a removable drive carry the same length-prefixed file.
fn receive(
    mut stream: impl Read,
    work: &Path,
    key: &Path,
    installed: &Path,
    keep: bool,
    free: u64,
    charge: i32,
) -> io::Result<PathBuf> {
    need((36..=100).contains(&charge) && free > 2 << 30)?;
    fs::create_dir(work)?;
    let mut header = [0; 16];
    stream.read_exact(&mut header)?;
    need(&header[..8] == b"UKERST01")?;
    let length = |i| u32::from_le_bytes(header[i..i + 4].try_into().unwrap()) as u64;
    need((1..=4096).contains(&length(8)) && (1..=1024).contains(&length(12)))?;
    let meta = work.join("manifest");
    let sig = work.join("signature");
    copy_exact(&mut stream, &meta, length(8))?;
    copy_exact(&mut stream, &sig, length(12))?;
    need(
        tool("openssl")
            .args(["dgst", "-sha256", "-verify"])
            .arg(key)
            .arg("-signature")
            .arg(sig)
            .arg(&meta)
            .status()?
            .success(),
    )?;
    let text = fs::read_to_string(meta)?;
    let fields: Vec<_> = text.lines().collect();
    let ["uke-reset-v1 xiaomi,uke aarch64 ext4", mode, system, bytes, unpacked, hash] =
        fields.as_slice()
    else {
        return Err(refused());
    };
    need(*mode == if keep { "keep-files" } else { "keep-system" })?;
    // A signed clean-system build ID binds the Fedora/Uke package and update
    // set. Refuse a downgrade or unknown baseline.
    let baseline = installed.join("usr/lib/uke/reset-baseline");
    need(
        baseline.canonicalize()? == baseline
            && system.len() == 64
            && system.bytes().all(|b| b.is_ascii_hexdigit())
            && read(&baseline) == *system,
    )?;
    let bundle = Bundle {
        bytes: bytes.parse().map_err(|_| refused())?,
        unpacked: unpacked.parse().map_err(|_| refused())?,
        hash: hash.to_string(),
    };
    need(
        bundle.bytes > 0
            && bundle.unpacked > 0
            && bundle
                .bytes
                .saturating_add(bundle.unpacked)
                .saturating_add(2 << 30)
                < free,
    )?;
    let archive = work.join("root.tar.zst");
    copy_exact(&mut stream, &archive, bundle.bytes)?;
    need(digest(&archive)? == bundle.hash)?;
    let stage = work.join("new");
    fs::create_dir(&stage)?;
    need(
        tool("tar")
            .args([
                "--extract",
                "--zstd",
                "--numeric-owner",
                "--xattrs",
                "--acls",
                "--selinux",
                "--file",
            ])
            .arg(archive)
            .arg("--directory")
            .arg(&stage)
            .status()?
            .success(),
    )?;
    let new_id = stage.join("usr/lib/uke/reset-baseline");
    need(new_id.canonicalize()? == new_id && read(new_id) == *system)?;
    for dir in ["etc", "home", "usr", "var"] {
        let p = stage.join(dir);
        need(p.canonicalize()? == p && p.is_dir())?
    }
    need(fs::read_dir(stage.join("home"))?.next().is_none())?;
    let accounts = ["passwd", "group", "shadow", "gshadow", "subuid", "subgid"];
    if keep {
        // The installer must supply the same system account IDs. Copy the account
        // databases together, never just passwd or the administrator's hash.
        for name in accounts {
            let src = installed.join("etc").join(name);
            if matches!(name, "subuid" | "subgid") && !src.try_exists()? {
                continue;
            }
            need(src.canonicalize()? == src && src.is_file())?;
            need(
                tool("rsync")
                    .args(["-aAX", "--numeric-ids"])
                    .arg(src)
                    .arg(stage.join("etc"))
                    .status()?
                    .success(),
            )?;
        }
        let home = installed.join("home");
        need(home.canonicalize()? == home && home.is_dir())?;
        need(
            tool("rsync")
                .args(["-aHAXx", "--numeric-ids"])
                .arg(home)
                .arg(&stage)
                .status()?
                .success(),
        )?;
    } else {
        let passwd = stage.join("etc/passwd");
        need(passwd.canonicalize()? == passwd)?;
        for l in fs::read_to_string(passwd)?.lines() {
            let id = l
                .split(':')
                .nth(2)
                .ok_or_else(refused)?
                .parse::<u32>()
                .map_err(|_| refused())?;
            need(id < 1000 || id == 65534)?
        }
    }
    let mut state = File::create(work.join("STAGED"))?;
    writeln!(state, "{mode}\n{system}\n{}", bundle.hash)?;
    state.sync_all()?;
    Ok(stage)
}
pub(super) fn media() -> Option<String> {
    let mut matches = vec![];
    for e in fs::read_dir("/sys/class/block").ok()?.flatten() {
        let path = e.path();
        if !path.join("partition").exists()
            || !path
                .canonicalize()
                .ok()?
                .components()
                .any(|part| part.as_os_str().to_string_lossy().starts_with("usb"))
        {
            continue;
        }
        let dev = format!("/dev/{}", e.file_name().to_str()?);
        if !dev.starts_with("/dev/sd") {
            continue;
        }
        matches.push(dev);
    }
    (matches.len() == 1).then(|| matches.remove(0))
}
struct Media;
impl Drop for Media {
    fn drop(&mut self) {
        unsafe {
            umount(c"/usb".as_ptr());
        }
    }
}
fn attach() -> Option<Media> {
    let dev = media()?;
    ["exfat", "vfat", "ext4"]
        .into_iter()
        .any(|f| mount_fs(&dev, "/usb", f, 15, if f == "ext4" { "noload" } else { "" }))
        .then_some(Media)
}
fn image(keep: bool) -> io::Result<File> {
    let dir = Path::new("/usb/uke-linux");
    need(dir.symlink_metadata()?.is_dir())?;
    regular(
        &dir.join(if keep {
            "keep-files.uke"
        } else {
            "keep-system.uke"
        }),
        128 << 30,
    )
}
pub fn scan() -> bool {
    attach().is_some_and(|_media| image(true).is_ok() || image(false).is_ok())
}
// Publish a staged system on a filesystem with an exchangeable root
// directory. The old root stays intact in the transaction for rollback.
// A bare ext4 mountpoint cannot be exchanged. Never fall back to an
// interrupted sequence of top-level directory moves or a live rsync.
fn exchange(stage: &Path, active: &Path) -> io::Result<()> {
    use std::ffi::CString;
    use std::os::unix::fs::MetadataExt;
    unsafe extern "C" {
        fn renameat2(a: i32, x: *const i8, b: i32, y: *const i8, flags: u32) -> i32;
    }
    need(stage != active && !stage.starts_with(active) && !active.starts_with(stage))?;
    for dir in [stage, active] {
        need(dir.canonicalize()? == dir && dir.is_dir() && dir.parent().is_some())?;
        need(dir.metadata()?.dev() == dir.parent().unwrap().metadata()?.dev())?;
    }
    need(stage.metadata()?.dev() == active.metadata()?.dev())?;
    let parent = File::open(stage.parent().unwrap())?;
    let other = File::open(active.parent().unwrap())?;
    let name = |p: &Path| CString::new(p.as_os_str().as_encoded_bytes()).map_err(|_| refused());
    let from = name(stage)?;
    let to = name(active)?;
    if !cfg!(test) {
        unsafe {
            super::sync();
        }
    }
    if unsafe { renameat2(-100, from.as_ptr().cast(), -100, to.as_ptr().cast(), 2) } != 0 {
        return Err(io::Error::last_os_error());
    }
    parent.sync_all()?;
    other.sync_all()
}
pub fn prepare(keep: bool, charge: i32) -> bool {
    let key = Path::new("/etc/uke-reset.pem");
    let root = Path::new("/stage/active");
    let work = Path::new("/stage/transaction");
    // A live reset needs independently provisioned scratch and an
    // exchangeable root directory. Never extract into the running root or RAM.
    if !key.is_file()
        || read("/etc/uke-recovery/reset-layout") != "exchange-root-v1"
        || !read("/proc/self/mountinfo")
            .lines()
            .any(|l| l.split_whitespace().nth(4) == Some("/stage"))
    {
        return false;
    }
    let free = unsafe { stage_free() };
    let media = attach();
    let receiver = if media.is_none() {
        super::usb::Receiver::bind().ok()
    } else {
        None
    };
    let stream = if let Some(acm) = receiver.as_ref() {
        acm.input()
    } else {
        image(keep)
    };
    let Ok(stream) = stream else { return false };
    let Ok(stage) = receive(stream, work, key, root, keep, free, charge) else {
        return false;
    };
    drop(receiver);
    drop(media);
    super::battery() >= 36 && exchange(&stage, root).is_ok()
}
unsafe extern "C" {
    fn stage_free() -> u64;
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounds() {
        let path = Path::new("/nonexistent");
        assert!(receive(&b""[..], path, path, path, true, u64::MAX, 10).is_err());
        assert!(receive(&b""[..], path, path, path, true, 100, 90).is_err());
    }
    #[test]
    #[ignore = "requires host-generated RSA fixture"]
    fn signed_modes() {
        let dir = std::env::var_os("UKE_RESET_FIXTURE").unwrap();
        let dir = PathBuf::from(dir);
        let key = dir.join("public.pem");
        let old = dir.join("old");
        for keep in [true, false] {
            let input = dir.join(if keep {
                "keep-files.uke"
            } else {
                "keep-system.uke"
            });
            let path = dir.join(if keep { "with" } else { "without" });
            let stage = receive(
                File::open(&input).unwrap(),
                &path,
                &key,
                &old,
                keep,
                10 << 30,
                80,
            )
            .unwrap();
            assert_eq!(stage.join("home/test/document").exists(), keep);
            assert_eq!(read(stage.join("etc/passwd")).contains("test:"), keep);
            assert!(!stage.join("opt/added").exists());
            assert!(stage.join("usr/lib/uke/updated").exists());
            exchange(&stage, &old).unwrap();
            assert_eq!(old.join("home/test/document").exists(), keep);
            assert!(!old.join("opt/added").exists());
            exchange(&stage, &old).unwrap();
            assert!(old.join("opt/added").exists());
            let mut bytes = fs::read(input).unwrap();
            let end = bytes.len() - 1;
            bytes[end] ^= 1;
            assert!(receive(
                bytes.as_slice(),
                &path.join("bad"),
                &key,
                &old,
                keep,
                10 << 30,
                80
            )
            .is_err());
            bytes[16] ^= 1;
            assert!(receive(
                bytes.as_slice(),
                &path.join("badsig"),
                &key,
                &old,
                keep,
                10 << 30,
                80
            )
            .is_err());
        }
    }
}

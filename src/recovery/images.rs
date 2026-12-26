// SPDX-License-Identifier: MIT
// The authenticated Recovery broker owns the network and the files.
#[path = "install_job.rs"]
mod install_job;
pub use install_job::request;
use std::{
    ffi::{c_char, CString},
    fs::{self, File},
    io::{self, Read, Seek, SeekFrom, Write},
    os::{
        fd::AsRawFd,
        unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

const API: &str = "https://api.github.com/repos/MCC45TR/uke-linux/releases?per_page=30";
const RELEASES: &str = "https://github.com/MCC45TR/uke-linux/releases/download";
const CDN: &str = "https://release-assets.githubusercontent.com/github-production-release-asset/";
const ROOT: &str = "/var/lib/uke-recovery";
const MAX_JSON: usize = 2 << 20;
#[cfg(target_arch = "aarch64")]
const NOFOLLOW: i32 = 0x8000;
#[cfg(not(target_arch = "aarch64"))]
const NOFOLLOW: i32 = 0x20000;
struct Asset {
    id: String,
    name: String,
    size: u64,
    tag: String,
    digest: String,
    signature: Option<Box<Asset>>,
}

fn tool(path: &str) -> Command {
    let mut c = Command::new(path);
    c.env_clear()
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    c
}

// Use the two Uke system archive conventions. Exclude boot, firmware, draft,
// incomplete and unhashed uploads. TSV fields are ASCII allowlisted before export.
const FILTER: &str = r#"
if length != 1 or (.[0]|type) != "array" then error("invalid releases") else .[0] end
| limit(64;
    .[] | select(.draft == false)
    | .tag_name as $tag | select($tag | strings | test("\\A[A-Za-z0-9][A-Za-z0-9._-]{0,95}\\z"))
    | .assets as $files
    | .assets[] | select(.state == "uploaded")
    | select(.name | strings | test("\\Afedora-?(rawhide|44|45)-(kde-plasma(-mobile)?|kde-mobile|gnome|cutefish|nextkde)-(uke-senemos-system-[0-9]{6}-r[0-9]{1,4}[.]img([.]zst)?|(bash|fish|zsh)-(ext4|btrfs|f2fs|xfs|zfs)-(singb|multib|sbab)-[0-9]{6}-[0-9]{4}[.]zip)\\z"))
    | select(.digest | strings | test("\\Asha256:[a-f0-9]{64}\\z"))
    | select(.id | numbers | . > 0 and . <= 9007199254740991 and . == floor)
    | select(.size | numbers | . > 0 and . <= 2147483648 and . == floor)
    | .name as $name
    | ([$files[] | select(.name == ($name + ".asc") and .state == "uploaded")
        | select(.digest | strings | test("\\Asha256:[a-f0-9]{64}\\z"))
        | select(.size | numbers | . > 0 and . <= 65536 and . == floor)
        | select(.id | numbers | . > 0 and . <= 9007199254740991 and . == floor)]
        | if length == 1 then .[0] else {} end) as $sig
    | [.id,.name,.size,$tag,.digest[7:],$sig.id,$sig.size,$sig.digest[7:]] | @tsv)
"#;

fn parse(json: &[u8]) -> io::Result<Vec<Asset>> {
    let mut jq = tool("/usr/bin/jq")
        .args(["-sr", FILTER])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    // Drain stdout concurrently: 64 signed rows may exceed the pipe size.
    let mut input = jq.stdin.take().unwrap();
    let json = json.to_vec();
    let writer = std::thread::spawn(move || input.write_all(&json));
    let out = jq.wait_with_output()?;
    writer
        .join()
        .map_err(|_| io::Error::other("catalog input"))??;
    if !out.status.success() {
        return Err(io::Error::other("Invalid GitHub catalog"));
    }
    let mut items = Vec::new();
    for row in String::from_utf8_lossy(&out.stdout).lines() {
        let fields: Vec<_> = row.split('\t').collect();
        let [id, name, size, tag, digest, sid, ssize, shash] = fields[..] else {
            return Err(io::Error::other("Invalid asset"));
        };
        items.push(Asset {
            id: id.into(),
            name: name.into(),
            size: size.parse().map_err(io::Error::other)?,
            tag: tag.into(),
            digest: digest.into(),
            signature: if sid.is_empty() {
                None
            } else {
                Some(Box::new(Asset {
                    id: sid.into(),
                    name: format!("{name}.asc"),
                    size: ssize.parse().map_err(io::Error::other)?,
                    tag: tag.into(),
                    digest: shash.into(),
                    signature: None,
                }))
            },
        });
    }
    Ok(items)
}

fn curl(limit: u64, timeout: &str) -> Command {
    let mut c = tool("/usr/bin/curl");
    c.args([
        "-q",
        "--silent",
        "--fail",
        "--globoff",
        "--proto",
        "=https",
        "--connect-timeout",
        "12",
        "--speed-limit",
        "1024",
        "--speed-time",
        "45",
        "--max-time",
        timeout,
        "--max-filesize",
        &limit.to_string(),
    ]);
    c
}

fn releases() -> io::Result<Vec<Asset>> {
    let mut child = curl(MAX_JSON as u64, "25")
        .arg(API)
        .stdout(Stdio::piped())
        .spawn()?;
    let mut json = Vec::new();
    let read = child
        .stdout
        .take()
        .unwrap()
        .take(MAX_JSON as u64 + 1)
        .read_to_end(&mut json);
    let status = child.wait()?;
    read?;
    if !status.success() || json.len() > MAX_JSON {
        return Err(io::Error::other("GitHub catalog unavailable"));
    }
    parse(&json)
}

fn partial(dir: &Path, a: &Asset) -> PathBuf {
    dir.join(format!(".partial-{}-{}", a.id, a.digest))
}
fn rows(items: &[Asset]) -> String {
    items
        .iter()
        .map(|a| {
            let bytes = partial(&Path::new(ROOT).join("downloads"), a)
                .symlink_metadata()
                .ok()
                .filter(|m| m.is_file() && m.len() <= a.size)
                .map_or(0, |m| m.len());
            let resume = if bytes > 0 {
                format!("↻ {}% · ", 100 * bytes / a.size)
            } else {
                String::new()
            };
            format!("{}\t{}\t{}\t{resume}{}\n", a.id, a.name, a.size, a.tag)
        })
        .collect()
}

pub fn catalog() -> io::Result<String> {
    Ok(rows(&releases()?))
}

fn trusted(url: &str) -> bool {
    url.starts_with(CDN)
        && url.len() <= 8192
        && url.bytes().all(|b| b.is_ascii_graphic() && b != b'\\')
}

fn location(asset: &Asset) -> io::Result<String> {
    // Do not follow arbitrary redirects or forward credentials. Validate the only
    // expected hop before making the separate request for the image.
    let output = curl(asset.size, "25")
        .args([
            "--head",
            "--output",
            "/dev/null",
            "--write-out",
            "%{http_code} %{redirect_url}",
        ])
        .arg(format!("{RELEASES}/{}/{}", asset.tag, asset.name))
        .output()?;
    let response = String::from_utf8(output.stdout).map_err(io::Error::other)?;
    if let Some(url) = response
        .strip_prefix("302 ")
        .filter(|u| output.status.success() && trusted(u))
    {
        return Ok(url.into());
    }
    Err(io::Error::other("Unexpected GitHub asset location"))
}

unsafe extern "C" {
    fn geteuid() -> u32;
    fn fstatvfs(fd: i32, buf: *mut u64) -> i32;
    fn linkat(from: i32, old: *const c_char, to: i32, new: *const c_char, flags: i32) -> i32;
}

fn space(file: &File, needed: u64) -> io::Result<()> {
    // Linux LP64 statvfs as in the file broker. Leave 2 GiB and spare inodes.
    let mut v = [0u64; 16];
    if unsafe { fstatvfs(file.as_raw_fd(), v.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    if v[1].saturating_mul(v[4]) < needed.saturating_add(2 << 30) || (v[5] != 0 && v[7] < 1025) {
        return Err(io::Error::from_raw_os_error(28));
    }
    Ok(())
}

fn transfer(
    mut reader: impl Read,
    file: &mut File,
    total: u64,
    mut progress: impl FnMut(u64, u64) -> io::Result<()>,
) -> io::Result<()> {
    let mut data = [0u8; 65536];
    let mut done = file.stream_position()?;
    let mut next = 0;
    while done < total {
        let n = reader.read(&mut data)?;
        if n == 0 || done + n as u64 > total {
            return Err(io::Error::other("Image length mismatch"));
        }
        file.write_all(&data[..n])?;
        done += n as u64;
        if done >= next || done == total {
            space(file, total - done)?;
            progress(done, total)?;
            next = done + (1 << 20);
        }
    }
    if reader.read(&mut data[..1])? != 0 {
        return Err(io::Error::other("Excess image data"));
    }
    Ok(())
}

// Concurrent fork/exec can briefly inherit the locked file description.
// Release the advisory lock on all return paths before closing our descriptor.
struct Unlock<'a>(&'a File);
impl Drop for Unlock<'_> {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}
fn save(
    dir: &Path,
    a: &Asset,
    receive: impl FnOnce(&mut File) -> io::Result<()>,
) -> io::Result<String> {
    let root = File::open(dir)?;
    root.try_lock()
        .map_err(|_| io::Error::other("Image download busy"))?;
    let _release = Unlock(&root);
    let path = dir.join(&a.name);
    if path.try_exists()? {
        return Err(io::Error::from(io::ErrorKind::AlreadyExists));
    }
    // Resume only the same GitHub asset and digest. No partial is eligible
    // for the ZIP picker. Rehash all bytes, including the previous prefix.
    let part = partial(dir, a);
    let mut f = File::options()
        .read(true)
        .write(true)
        .mode(0o600)
        .create(true)
        .truncate(false)
        .custom_flags(NOFOLLOW | 0x800)
        .open(&part)?;
    let meta = f.metadata()?;
    if !meta.is_file()
        || meta.uid() != unsafe { geteuid() }
        || meta.nlink() != 1
        || meta.mode() & 0o077 != 0
    {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    if meta.len() > a.size {
        f.set_len(0)?;
    }
    let offset = f.seek(SeekFrom::End(0))?;
    space(&root, a.size - offset)?;
    if let Err(e) = receive(&mut f) {
        let len = f.metadata()?.len();
        if len == 0 || len >= a.size {
            fs::remove_file(&part)?;
        }
        return Err(e);
    }
    f.sync_all()?;
    if f.metadata()?.len() != a.size || digest(&mut f)? != a.digest {
        fs::remove_file(part)?;
        return Err(io::Error::other("SHA-256 mismatch"));
    }
    // linkat with AT_SYMLINK_FOLLOW on the open fd never replaces a destination.
    let src = CString::new(format!("/proc/self/fd/{}", f.as_raw_fd())).unwrap();
    let dst = CString::new(a.name.as_bytes()).map_err(io::Error::other)?;
    if unsafe { linkat(-100, src.as_ptr(), root.as_raw_fd(), dst.as_ptr(), 0x400) } != 0 {
        return Err(io::Error::last_os_error());
    }
    fs::remove_file(part)?;
    root.sync_all()?;
    Ok(path.to_string_lossy().into_owned())
}

pub(crate) fn digest(file: &mut File) -> io::Result<String> {
    file.rewind()?;
    let hash = tool("/usr/bin/sha256sum")
        .stdin(file.try_clone()?)
        .output()?;
    if !hash.status.success()
        || hash.stdout.len() < 64
        || !hash.stdout[..64].iter().all(u8::is_ascii_hexdigit)
    {
        return Err(io::Error::other("SHA-256 failed"));
    }
    Ok(String::from_utf8_lossy(&hash.stdout[..64]).into_owned())
}
fn downloads() -> io::Result<PathBuf> {
    let dir = Path::new(ROOT).join("downloads");
    for p in [Path::new(ROOT), &dir] {
        if p == dir {
            match fs::DirBuilder::new().mode(0o700).create(p) {
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                other => other?,
            }
        }
        let meta = fs::symlink_metadata(p)?;
        if !meta.is_dir() || meta.uid() != 0 || meta.mode() & 0o077 != 0 {
            return Err(io::Error::from(io::ErrorKind::PermissionDenied));
        }
    }
    Ok(dir)
}
pub fn download(id: &str, progress: impl FnMut(u64, u64) -> io::Result<()>) -> io::Result<String> {
    if id.is_empty() || id.len() > 16 || !id.bytes().all(|b| b.is_ascii_digit()) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let asset = releases()?
        .into_iter()
        .find(|a| a.id == id)
        .ok_or_else(|| io::Error::other("Image unavailable"))?;
    let dir = downloads()?;
    if let Some(sig) = &asset.signature {
        if dir.join(&sig.name).try_exists()? {
            let mut file = install_job::regular(&dir.join(&sig.name), 65536)?;
            if digest(&mut file)? != sig.digest {
                return Err(io::Error::other("Signature conflict"));
            }
        } else {
            fetch(&dir, sig, |_, _| Ok(()))?;
        }
    }
    fetch(&dir, &asset, progress)
}
fn fetch(
    dir: &Path,
    asset: &Asset,
    mut progress: impl FnMut(u64, u64) -> io::Result<()>,
) -> io::Result<String> {
    save(dir, asset, |file| {
        let offset = file.stream_position()?;
        progress(offset, asset.size)?;
        if offset == asset.size {
            return Ok(());
        }
        let url = location(asset)?;
        let mut child = curl(asset.size, "3600")
            .args(["--continue-at", &offset.to_string()])
            .arg(url)
            .stdout(Stdio::piped())
            .spawn()?;
        let result = transfer(child.stdout.take().unwrap(), file, asset.size, progress);
        if result.is_err() {
            let _ = child.kill();
        }
        let status = child.wait()?;
        result?;
        if !status.success() {
            return Err(io::Error::other("Image download failed"));
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    const NAME: &str = "fedora-rawhide-gnome-uke-senemos-system-021126-r4.img.zst";
    const TAG: &str = "fedora-rawhide-uke-senemos-021126-r4";
    const HASH: &str = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    fn fixture() -> String {
        format!(
            r#"[{{"draft":false,"tag_name":"{TAG}","assets":[{{"id":123,"name":"{NAME}","size":3,"state":"uploaded","digest":"sha256:{HASH}"}}]}}]"#
        )
    }
    #[test]
    fn bounded_catalog_includes_zip() {
        let json = fixture().replace(NAME, "fedora45-kde-mobile-fish-btrfs-sbab-241226-1430.zip");
        let releases = vec![&json[1..json.len() - 1]; 200].join(",");
        assert_eq!(parse(format!("[{releases}]").as_bytes()).unwrap().len(), 64);
    }
    #[test]
    fn signature_must_belong_to_the_same_asset() {
        let name = "fedora45-gnome-bash-ext4-singb-241226-1600.zip";
        let sidecar = format!(
            r#",{{"id":124,"name":"{name}.asc","size":345,"state":"uploaded","digest":"sha256:{HASH}"}}"#
        );
        let json = fixture()
            .replace(NAME, name)
            .replacen("]}", &format!("{sidecar}]}}"), 1);
        let signed = parse(json.as_bytes()).unwrap();
        assert_eq!(signed.len(), 1);
        let sig = signed[0].signature.as_ref().unwrap();
        assert_eq!(sig.name, format!("{name}.asc"));
        assert_eq!(sig.digest, HASH);
        for malformed in [
            json.replace(".zip.asc", ".other.zip.asc"),
            json.replace(":345,", ":65537,"),
            json.replace(&sidecar, &sidecar.repeat(2)),
        ] {
            assert!(parse(malformed.as_bytes()).unwrap()[0].signature.is_none());
        }
    }
    #[test]
    fn published_images_only() {
        let json = fixture();
        let items = parse(json.as_bytes()).unwrap();
        assert_eq!(rows(&items), format!("123\t{NAME}\t3\t{TAG}\n"));
        for bad in [
            json.replace(NAME, "fedora-rawhide-uke-senemos-boot-021126-r4.img"),
            json.replace(NAME, "../system.img"),
            json.replace(TAG, "tag\\t1"),
            json.replace(HASH, "bad"),
            json.replace("false", "true"),
            json.replace("uploaded", "open"),
            json.replace(":3,", ":0,"),
        ] {
            assert!(parse(bad.as_bytes()).unwrap().is_empty());
        }
        assert!(parse(b"{}").is_err());
        assert!(download("../", |_, _| Ok(())).is_err());
    }
    #[test]
    fn only_github_release_storage() {
        assert!(trusted(&format!("{CDN}1234/abc?test=1&value=%20")));
        for bad in [
            "http://release-assets.githubusercontent.com/a",
            "https://release-assets.githubusercontent.com.evil/a",
            "https://release-assets.githubusercontent.com@evil/a",
            "https://example.org/",
        ] {
            assert!(!trusted(bad));
        }
    }
    #[test]
    fn verify_before_publish() {
        let root = std::env::temp_dir().join(format!("uke-images-{}", std::process::id()));
        fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
        {
            let handle = File::open(&root).unwrap();
            handle.try_lock().unwrap();
            let inherited = handle.try_clone().unwrap();
            drop(Unlock(&handle));
            let other = File::open(&root).unwrap();
            other.try_lock().unwrap();
            drop(inherited);
        }
        let asset = parse(fixture().as_bytes()).unwrap().remove(0);
        for data in ["abcd", "abd"] {
            assert!(save(&root, &asset, |f| transfer(
                data.as_bytes(),
                f,
                3,
                |_, _| Ok(())
            ))
            .is_err());
            assert_eq!(fs::read_dir(&root).unwrap().count(), 0);
        }
        assert!(save(&root, &asset, |f| transfer(
            "abc".as_bytes(),
            f,
            3,
            |_, _| Err(io::Error::other("cancel"))
        ))
        .is_err());
        let mut count = 0;
        assert!(save(&root, &asset, |f| transfer(&b"ab"[..], f, 3, |_, _| Ok(()))).is_err());
        assert_eq!(fs::read(partial(&root, &asset)).unwrap(), b"ab");
        assert!(!root.join(NAME).exists());
        let path = save(&root, &asset, |f| {
            assert_eq!(f.stream_position()?, 2);
            transfer("c".as_bytes(), f, 3, |n, _| {
                count = n;
                Ok(())
            })
        })
        .unwrap();
        assert_eq!(count, 3);
        assert!(save(&root, &asset, |_| panic!()).is_err());
        assert_eq!(fs::read(&path).unwrap(), b"abc");
        assert_eq!(fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
        fs::remove_file(path).unwrap();
        fs::remove_dir(root).unwrap();
    }
}

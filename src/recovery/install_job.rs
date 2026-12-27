// SPDX-License-Identifier: MIT
// Operate inside the authenticated network worker only. Stage the builder's
// fastboot pair. There is no supported way to replace its mounted root here.
use super::*;

const USB: &str = "/run/uke-usb";
const KEYRING: &str = "/etc/uke-recovery/images.gpg";
const MAX_ARCHIVE: u64 = 16 << 30;
const MAX_SIGNATURE: u64 = 65536;

fn require(ok: bool) -> io::Result<()> {
    if !ok {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(())
}
fn archive_name(s: &str) -> bool {
    s.len() <= 180
        && s.ends_with(".zip")
        && s.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"-_.+ ".contains(&c))
}
fn sha(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}
pub(super) fn regular(path: &Path, max: u64) -> io::Result<File> {
    require(path.symlink_metadata()?.is_file())?;
    let file = File::options()
        .read(true)
        .custom_flags(NOFOLLOW | 0x800)
        .open(path)?;
    let m = file.metadata()?;
    require(m.is_file() && (1..=max).contains(&m.len()))?;
    Ok(file)
}
fn list(root: &Path, source: &str) -> io::Result<String> {
    require(root.canonicalize()? == root)?;
    let mut rows = Vec::new();
    for item in fs::read_dir(root)?.take(4096) {
        let entry = item?;
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if !archive_name(&name) {
            continue;
        }
        if let Ok(file) = regular(&entry.path(), MAX_ARCHIVE) {
            let size = file.metadata()?.len();
            let sig = regular(&root.join(format!("{name}.asc")), MAX_SIGNATURE).is_ok();
            rows.push(format!(
                "{source}:{name}\t{name}\t{size}\t{}\n",
                if sig { "ASC" } else { "-" }
            ));
            if rows.len() == 64 {
                break;
            }
        }
    }
    rows.sort();
    Ok(rows.concat())
}
pub fn request(op: u8, arg: &str) -> io::Result<String> {
    let downloads = downloads()?;
    let usb = Path::new(USB);
    match op {
        20 | 21 if arg.is_empty() => {
            return if op == 20 {
                list(&downloads, "D")
            } else {
                list(usb, "U")
            }
        }
        22 | 23 => {}
        _ => return Err(io::ErrorKind::InvalidInput.into()),
    }
    let (expected, key) = if op == 23 {
        let (hash, k) = arg.split_once(':').ok_or(io::ErrorKind::InvalidInput)?;
        require(sha(hash))?;
        (Some(hash), k)
    } else {
        (None, arg)
    };
    let (source, name) = key.split_once(':').ok_or(io::ErrorKind::InvalidInput)?;
    let root = match source {
        "D" => downloads.as_path(),
        "U" => usb,
        _ => return Err(io::ErrorKind::InvalidInput.into()),
    };
    prepare(&downloads, root, name, Path::new(KEYRING), expected)
}

struct Scratch(PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn folder(path: &Path) -> io::Result<()> {
    fs::DirBuilder::new().mode(0o700).create(path)
}
fn new_file(path: &Path) -> io::Result<File> {
    File::options()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
}
fn copy(mut source: File, path: &Path, limit: u64) -> io::Result<File> {
    let n = source.metadata()?.len();
    require(n > 0 && n <= limit)?;
    let mut file = new_file(path)?;
    require(io::copy(&mut (&mut source).take(n), &mut file)? == n)?;
    Ok(file)
}
// Do not let gpgv search its default keyrings or trust keys from removable
// media. Accept only binary-document signatures using SHA-256/384/512.
fn verify(key: &Path, signature: &Path, archive: &Path) -> io::Result<bool> {
    let output = tool("/usr/bin/gpgv")
        .args(["--status-fd", "1", "--keyring"])
        .arg(key)
        .arg("--")
        .arg(signature)
        .arg(archive)
        .output()?;
    if !output.status.success() {
        return Ok(false);
    }
    let status = String::from_utf8_lossy(&output.stdout);
    for line in status.lines() {
        if matches!(
            line.split_ascii_whitespace().nth(1),
            Some(
                "BADSIG"
                    | "ERRSIG"
                    | "EXPSIG"
                    | "EXPKEYSIG"
                    | "REVKEYSIG"
                    | "KEYREVOKED"
                    | "KEYEXPIRED"
                    | "SIGEXPIRED"
            )
        ) {
            return Ok(false);
        }
    }
    let mut records = status
        .lines()
        .filter_map(|s| s.strip_prefix("[GNUPG:] VALIDSIG "));
    let Some(record) = records.next() else {
        return Ok(false);
    };
    let f: Vec<_> = record.split_ascii_whitespace().collect();
    Ok(
        records.next().is_none()
            && f.len() >= 9
            && matches!(f[7], "8" | "9" | "10")
            && f[8] == "00",
    )
}
fn trusted_key(key: &Path) -> bool {
    [key.parent().unwrap(), key].iter().all(|p| {
        p.canonicalize().is_ok_and(|v| v == *p)
            && p.symlink_metadata()
                .is_ok_and(|m| m.uid() == unsafe { geteuid() } && m.mode() & 0o022 == 0)
    }) && regular(key, 4 << 20).is_ok()
}
fn bounded(cmd: &mut Command, limit: u64, mut dest: impl Write) -> io::Result<u64> {
    let mut child = cmd.stdout(Stdio::piped()).spawn()?;
    let result = io::copy(&mut child.stdout.take().unwrap().take(limit + 1), &mut dest);
    if !matches!(result,Ok(n) if n<=limit) {
        let _ = child.kill();
    }
    let success = child.wait()?.success();
    let n = result?;
    require(success && n > 0 && n <= limit)?;
    Ok(n)
}
fn member(archive: &Path, name: &str, limit: u64, output: &Path) -> io::Result<File> {
    let mut f = new_file(output)?;
    bounded(
        tool("/usr/bin/unzip").arg("-p").arg(archive).arg(name),
        limit,
        &mut f,
    )?;
    f.sync_all()?;
    Ok(f)
}

struct Plan {
    profile: String,
    partition: String,
    raw_bytes: u64,
    boot_bytes: u64,
    root_sha: String,
    boot_sha: String,
    raw_sha: String,
}
// The exact public-builder layout. Reject test-only super archives, private
// calibration payloads and mixed boot/root profiles. Never execute ZIP scripts.
const PROFILE: &str = r#"
if length==1 then .[0] else empty end
|select(.target=="image" and .device=="uke" and .architecture=="aarch64" and .distribution=="fedora"
    and .image_built==true and .sparse_roundtrip_verified==true and .independent_aosp_decoder_verified==true
    and .device_private_data_included==false and .rpm_transaction_validated==true
    and ((.partition=="userdata" and .mode=="singleboot") or (.partition=="linux" and .mode=="multiboot"))
    and (.fedora_release|IN("44","45","rawhide")) and (.desktop|IN("kde","gnome","plasma-mobile"))
    and (.default_shell|IN("bash","fish","zsh")) and (.filesystem|IN("ext4","f2fs","btrfs","xfs"))
    and (.kernel_release|strings|test("\\A[0-9][0-9a-zA-Z.+_-]{2,79}\\z"))
    and (.root_raw_bytes|type=="number") and (.boot_bytes|type=="number"))
|[.fedora_release,.desktop,.default_shell,.filesystem,.kernel_release,.partition,.root_raw_bytes,
    .boot_bytes,.root_sparse_sha256,.boot_sha256,.root_raw_sha256,.mode,
    (if .channel=="dev" then "Dev" elif .channel=="stable" then "Stable" else "—" end),
    (if .boot_profile=="userdata-super" then "super" else "—" end)] | @tsv
"#;
fn plan(manifest: &Path) -> io::Result<Plan> {
    let mut out = Vec::new();
    bounded(
        tool("/usr/bin/jq").args(["-ser", PROFILE]).arg(manifest),
        512,
        &mut out,
    )?;
    parse_profile(&out)
}
fn parse_profile(out: &[u8]) -> io::Result<Plan> {
    let text = std::str::from_utf8(out).map_err(io::Error::other)?;
    let fields: Vec<_> = text.trim_end().split('\t').collect();
    let [release, desktop, shell, fs, kernel, partition, raw, boot, root_sha, boot_sha, raw_sha, mode, channel, layout] =
        fields[..]
    else {
        return Err(io::ErrorKind::InvalidData.into());
    };
    let raw_bytes = raw.parse::<u64>().map_err(io::Error::other)?;
    let boot_bytes = boot.parse::<u64>().map_err(io::Error::other)?;
    require(
        (4096..=64 << 30).contains(&raw_bytes)
            && raw_bytes % 4096 == 0
            && (8192..=256 << 20).contains(&boot_bytes)
            && sha(raw_sha)
            && sha(root_sha)
            && sha(boot_sha),
    )?;
    let desktop = match desktop {
        "kde" => "KDE Plasma",
        "gnome" => "GNOME",
        "plasma-mobile" => "Plasma Mobile",
        _ => return Err(io::ErrorKind::InvalidData.into()),
    };
    let layout = if layout == "super" { " + super" } else { "" };
    Ok(Plan {
        profile: format!(
            "Fedora {release} · {channel} · {desktop} · {shell} · {fs} · {mode}{layout} · {kernel}"
        ),
        partition: partition.into(),
        raw_bytes,
        boot_bytes,
        root_sha: root_sha.into(),
        boot_sha: boot_sha.into(),
        raw_sha: raw_sha.into(),
    })
}

// Untrusted metadata is for display only. Use the open descriptor, never
// extract a path or execute an archive member. jq rejects multiple documents.
fn preview(file: &File) -> io::Result<Plan> {
    let mut manifest = Vec::new();
    bounded(
        tool("/usr/bin/unzip")
            .args(["-p", "/proc/self/fd/0", "manifest.json"])
            .stdin(file.try_clone()?),
        2 << 20,
        &mut manifest,
    )?;
    let mut jq = tool("/usr/bin/jq")
        .args(["-ser", PROFILE])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let sent = jq.stdin.take().unwrap().write_all(&manifest);
    let output = jq.wait_with_output()?;
    sent?;
    require(output.status.success() && output.stdout.len() <= 512)?;
    parse_profile(&output.stdout)
}
fn summary(status: &str, sum: &str, plan: &Plan) -> String {
    format!(
        "{status}\t{sum}\t{}\t{}\t{}\t{}",
        plan.profile, plan.partition, plan.raw_bytes, plan.boot_bytes
    )
}
fn inspect(archive: &Path, stage: &Path) -> io::Result<Plan> {
    let mut names = Vec::new();
    bounded(
        tool("/usr/bin/unzip").arg("-Z1").arg(archive),
        1024,
        &mut names,
    )?;
    let mut names = std::str::from_utf8(&names)
        .map_err(io::Error::other)?
        .lines()
        .collect::<Vec<_>>();
    names.sort();
    let mut pair = vec!["SHA256SUMS", "boot.img", "manifest.json", "userdata.img"];
    let mut multi = pair.clone();
    multi[3] = "linux.img";
    multi.sort();
    let minimal = names == pair || names == multi;
    if !minimal {
        // A signed full Fastboot bundle is also an input for staging
        // the boot + root pair. Never run scripts or apply extra images.
        pair.extend([
            "android-info.txt",
            "fastboot-info.txt",
            "README.txt",
            "super_empty.img",
            "dtbo.img",
            "rescue-boot.img",
            "super.img",
            "esp.img",
            "install.sh",
            "install.ps1",
            "android-backup-manifest.sh",
        ]);
        if names.contains(&"boot-a.img") {
            pair.extend(["boot-a.img", "boot-b.img"]);
        }
        pair.sort();
        require(names == pair)?;
    }
    let manifest = stage.join("manifest.json");
    let mut info = member(archive, "manifest.json", 2 << 20, &manifest)?;
    let plan = plan(&manifest)?;
    let root = format!("{}.img", plan.partition);
    require(names.contains(&root.as_str()))?;
    let sums = stage.join("SHA256SUMS");
    member(archive, "SHA256SUMS", 4096, &sums)?;
    let hashes = fs::read_to_string(sums)?;
    let mut actual = hashes.lines().collect::<Vec<_>>();
    actual.sort();
    let mut expected = [
        format!("{}  manifest.json", digest(&mut info)?),
        format!("{}  boot.img", plan.boot_sha),
        format!("{}  {root}", plan.root_sha),
    ];
    expected.sort();
    if !minimal {
        let mut entries = Vec::new();
        for row in &actual {
            let (hash, name) = row.split_once("  ").ok_or(io::ErrorKind::InvalidData)?;
            require(sha(hash) && name != "SHA256SUMS")?;
            entries.push(name);
        }
        entries.push("SHA256SUMS");
        entries.sort();
        require(entries == names)?;
        actual.retain(|row| expected.iter().any(|e| e == row));
    }
    require(actual == expected)?;
    Ok(plan)
}
fn word(bytes: &[u8], offset: usize) -> u64 {
    u32::from_le_bytes(bytes[offset..offset + 4].try_into().unwrap()) as u64
}
// Match the builder's boot/boot-image.cpp v4 and check-root admission.
fn boot_header(header: &[u8; 1584], size: u64, partition: &str) -> io::Result<()> {
    let pages = |off| word(header, off).div_ceil(4096) * 4096;
    require(
        &header[..8] == b"ANDROID!"
            && word(header, 40) == 4
            && word(header, 20) == 1584
            && word(header, 8) > 0
            && header[24..40] == [0; 16]
            && 4096 + pages(8) + pages(12) + pages(1580) <= size,
    )?;
    let cmd = &header[44..1580];
    let n = cmd
        .iter()
        .position(|&b| b == 0)
        .ok_or(io::ErrorKind::InvalidData)?;
    let mut roots = std::str::from_utf8(&cmd[..n])
        .map_err(io::Error::other)?
        .split_ascii_whitespace()
        .filter_map(|v| v.strip_prefix("senemos.root="));
    require(roots.next().unwrap_or("linux") == partition && roots.next().is_none())
}

// Check the builder's complete-coverage sparse codec in a single pass. Stream
// the expanded bytes to sha256sum, never allocating a raw disk image.
fn expand(mut input: impl Read, mut output: impl Write, raw: u64) -> io::Result<()> {
    let mut h = [0u8; 28];
    input.read_exact(&mut h)?;
    let chunks = word(&h, 20);
    let mut left = word(&h, 16);
    require(
        word(&h, 0) == 0xed26ff3a
            && word(&h, 4) == 1
            && word(&h, 8) == (12 << 16) + 28
            && word(&h, 12) == 4096
            && word(&h, 24) == 0
            && left * 4096 == raw
            && chunks > 0
            && chunks <= left,
    )?;
    let mut data = [0u8; 65536];
    for _ in 0..chunks {
        input.read_exact(&mut h[..12])?;
        let blocks = word(&h, 4);
        let size = blocks * 4096;
        require(blocks > 0 && blocks <= left)?;
        match word(&h, 0) {
            0xcac1 if word(&h, 8) == 12 + size => {
                require(io::copy(&mut (&mut input).take(size), &mut output)? == size)?;
            }
            0xcac2 if word(&h, 8) == 16 => {
                let mut pattern = [0u8; 4];
                input.read_exact(&mut pattern)?;
                let buf = &mut data[..size.min(65536) as usize];
                for v in buf.chunks_exact_mut(4) {
                    v.copy_from_slice(&pattern);
                }
                let mut remaining = size;
                while remaining != 0 {
                    let n = remaining.min(buf.len() as u64);
                    output.write_all(&buf[..n as usize])?;
                    remaining -= n;
                }
            }
            _ => return Err(io::ErrorKind::InvalidData.into()),
        }
        left -= blocks;
    }
    require(left == 0 && input.read(&mut h[..1])? == 0)
}
fn extract(archive: &Path, stage: &Path, p: &Plan) -> io::Result<()> {
    let limit = p.raw_bytes + p.raw_bytes / 4096 * 12 + 28;
    space(&File::open(stage)?, limit + p.boot_bytes)?;
    let mut boot = member(archive, "boot.img", p.boot_bytes, &stage.join("boot.img"))?;
    let mut header = [0u8; 1584];
    boot.rewind()?;
    boot.read_exact(&mut header)?;
    boot_header(&header, p.boot_bytes, &p.partition)?;
    require(boot.metadata()?.len() == p.boot_bytes && digest(&mut boot)? == p.boot_sha)?;
    let name = format!("{}.img", p.partition);
    let mut root = member(archive, &name, limit, &stage.join(&name))?;
    require(digest(&mut root)? == p.root_sha)?;
    root.rewind()?;
    let mut sum = tool("/usr/bin/sha256sum")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let decoded = expand(
        io::BufReader::new(root),
        sum.stdin.take().unwrap(),
        p.raw_bytes,
    );
    let out = sum.wait_with_output()?;
    decoded?;
    require(out.status.success() && out.stdout.get(..64) == Some(p.raw_sha.as_bytes()))?;
    File::open(stage)?.sync_all()
}
fn publish(stage: &Path, to: &Path) -> io::Result<()> {
    unsafe extern "C" {
        fn renameat2(od: i32, a: *const i8, nd: i32, b: *const i8, flags: u32) -> i32;
    }
    let old = CString::new(stage.as_os_str().as_encoded_bytes()).map_err(io::Error::other)?;
    let new = CString::new(to.as_os_str().as_encoded_bytes()).map_err(io::Error::other)?;
    if unsafe { renameat2(-100, old.as_ptr().cast(), -100, new.as_ptr().cast(), 1) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}
// An optional, single-record archive checksum detects transport errors.
// A matching sidecar alone must never authorize staging.
fn checksum(root: &Path, name: &str, sum: &str) -> io::Result<Option<bool>> {
    let path = root.join(format!("{name}.sha256"));
    if !path.try_exists()? {
        return Ok(None);
    }
    let mut value = String::new();
    regular(&path, 512)?.take(513).read_to_string(&mut value)?;
    let value = value.trim_end_matches(['\r', '\n']);
    let ok = value.get(..64).is_some_and(|v| v.eq_ignore_ascii_case(sum))
        && (value.len() == 64
            || value[64..] == format!("  {name}")
            || value[64..] == format!(" *{name}"));
    Ok(Some(ok))
}
fn prepare(
    downloads: &Path,
    root: &Path,
    name: &str,
    key: &Path,
    expected: Option<&str>,
) -> io::Result<String> {
    require(archive_name(name) && root.canonicalize()? == root)?;
    let handle = File::open(downloads)?;
    handle
        .try_lock()
        .map_err(|_| io::Error::other("download busy"))?;
    let _lock = Unlock(&handle);
    let mut file = regular(&root.join(name), MAX_ARCHIVE)?;
    let detached = root.join(format!("{name}.asc"));
    if !detached.try_exists()? || !trusted_key(key) {
        require(expected.is_none())?;
        let sum = digest(&mut file)?;
        let check = checksum(root, name, &sum)?;
        let status = if check == Some(false) {
            "checksum"
        } else if detached.try_exists()? {
            "key"
        } else if check == Some(true) {
            "hash"
        } else {
            "unsigned"
        };
        if status != "checksum" {
            if let Ok(p) = preview(&file) {
                return Ok(summary(status, &sum, &p));
            }
        }
        return Ok(format!("{status}\t{sum}"));
    }
    let sig = regular(&detached, MAX_SIGNATURE)?;
    // Snapshot before verification. A USB device can change between reads.
    space(&handle, file.metadata()?.len() + (4 << 20))?;
    let dir = downloads.join(format!(".install-{}", std::process::id()));
    folder(&dir)?;
    let tmp = Scratch(dir);
    let archive = tmp.0.join("archive.zip");
    let signature = tmp.0.join("archive.zip.asc");
    let sum = digest(&mut copy(file, &archive, MAX_ARCHIVE)?)?;
    require(expected.is_none_or(|v| v == sum))?;
    if checksum(root, name, &sum)? == Some(false) {
        require(expected.is_none())?;
        return Ok(format!("checksum\t{sum}"));
    }
    copy(sig, &signature, MAX_SIGNATURE)?;
    if !verify(key, &signature, &archive)? {
        require(expected.is_none())?;
        return Ok(format!("invalid\t{sum}"));
    }
    let stage = tmp.0.join("payload");
    folder(&stage)?;
    let Ok(plan) = inspect(&archive, &stage) else {
        require(expected.is_none())?;
        return Ok(format!("format\t{sum}"));
    };
    let to = downloads.join(&sum);
    if expected.is_some() {
        if to.try_exists()? {
            return Err(io::ErrorKind::AlreadyExists.into());
        }
        extract(&archive, &stage, &plan)?;
        publish(&stage, &to)?;
        handle.sync_all()?;
        return Ok(to.to_string_lossy().into_owned());
    }
    Ok(format!(
        "ready\t{sum}\t{}\t{}\t{}\t{}",
        plan.profile, plan.partition, plan.raw_bytes, plan.boot_bytes
    ))
}

#[test]
#[ignore = "local builder ZIP with expected desktop"]
fn local_fastboot_profile() {
    let input = PathBuf::from(std::env::var_os("UKE_TEST_FASTBOOT").unwrap());
    let dir = std::env::temp_dir().join(format!("uke-manifest-{}", std::process::id()));
    folder(&dir).unwrap();
    let scratch = Scratch(dir);
    let p = preview(&regular(&input, MAX_ARCHIVE).unwrap()).unwrap();
    assert!(p
        .profile
        .contains(&std::env::var("UKE_TEST_DESKTOP").unwrap()));
    assert_eq!(p.profile, inspect(&input, &scratch.0).unwrap().profile);
    println!("{}", p.profile);
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn media_names_and_unsigned_archives() {
        let path = std::env::temp_dir().join(format!("uke-zip-{}", std::process::id()));
        folder(&path).unwrap();
        let _clean = Scratch(path.clone());
        let key = path.join("keyring.gpg");
        fs::write(path.join("sideload.zip"), b"abc").unwrap();
        symlink("sideload.zip", path.join("link.zip")).unwrap();
        for bad in [
            "../sideload.zip",
            "/test.zip",
            "sub/test.zip",
            "sideload.zip.asc",
            ".hidden.zip",
            "s\t.zip",
            "-file.zip",
        ] {
            assert!(!archive_name(bad));
        }
        assert_eq!(
            list(&path, "D").unwrap(),
            "D:sideload.zip\tsideload.zip\t3\t-\n"
        );
        let check = |name, hash: Option<&str>| prepare(&path, &path, name, &key, hash);
        assert!(check("link.zip", None).is_err());
        assert!(check("../sideload.zip", None).is_err());
        let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        assert_eq!(
            check("sideload.zip", None).unwrap(),
            format!("unsigned\t{hash}")
        );
        assert!(check("sideload.zip", Some(hash)).is_err());
        let side = path.join("sideload.zip.sha256");
        fs::write(&side, format!("{hash}  other.zip\n")).unwrap();
        assert_eq!(
            check("sideload.zip", None).unwrap(),
            format!("checksum\t{hash}")
        );
        fs::write(&side, format!("{hash}  sideload.zip\n")).unwrap();
        assert_eq!(
            check("sideload.zip", None).unwrap(),
            format!("hash\t{hash}")
        );
        assert!(check("sideload.zip", Some(hash)).is_err());
        fs::write(path.join("sideload.zip.asc"), b"unsigned").unwrap();
        assert_eq!(check("sideload.zip", None).unwrap(), format!("key\t{hash}"));
        assert!(check("sideload.zip", Some(hash)).is_err());
        assert!(!path.join(hash).exists());
    }
    #[test]
    fn boot_requires_exact_partition_and_valid_v4_header() {
        let mut h = [0u8; 1584];
        h[..8].copy_from_slice(b"ANDROID!");
        h[8..12].copy_from_slice(&4096u32.to_le_bytes());
        h[20..24].copy_from_slice(&1584u32.to_le_bytes());
        h[40..44].copy_from_slice(&4u32.to_le_bytes());
        assert!(boot_header(&h, 8192, "linux").is_ok());
        assert!(boot_header(&h, 8191, "linux").is_err());
        assert!(boot_header(&h, 8192, "userdata").is_err());
        let cmd = b"senemos.root=userdata";
        h[44..44 + cmd.len()].copy_from_slice(cmd);
        assert!(boot_header(&h, 8192, "userdata").is_ok());
        assert!(boot_header(&h, 8192, "linux").is_err());
        h[44 + cmd.len()] = b' ';
        h[45 + cmd.len()..45 + 2 * cmd.len()].copy_from_slice(cmd);
        assert!(boot_header(&h, 8192, "userdata").is_err());
    }
    #[test]
    fn sparse_requires_complete_explicit_coverage() {
        let mut fixture = Vec::new();
        for word in [
            0xed26ff3au32,
            1,
            (12 << 16) + 28,
            4096,
            2,
            2,
            0,
            0xcac2,
            1,
            16,
            0x11223344,
            0xcac1,
            1,
            4108,
        ] {
            fixture.extend_from_slice(&word.to_le_bytes());
        }
        fixture.extend_from_slice(&[13; 4096]);
        let mut output = Vec::new();
        expand(fixture.as_slice(), &mut output, 8192).unwrap();
        assert_eq!(&output[..4096], &0x11223344u32.to_le_bytes().repeat(1024));
        assert_eq!(&output[4096..], &[13; 4096]);
        let reject = |input: &[u8]| assert!(expand(input, io::sink(), 8192).is_err());
        reject(&fixture[..fixture.len() - 1]);
        fixture.push(0);
        reject(&fixture);
        fixture.pop();
        for (offset, value) in [
            (0, 0),
            (28, 0xcac3),
            (32, 3),
            (36, 12),
            (44, 0xcac3),
            (20, 1),
            (16, 3),
        ] {
            let mut wrong = fixture.clone();
            wrong[offset..offset + 4].copy_from_slice(&u32::to_le_bytes(value));
            reject(&wrong);
        }
    }
}

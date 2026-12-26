// SPDX-License-Identifier: MIT
//! Repairs only the installed modules tree, never boot slots or RPM state.
use std::{
    fs::{self, File},
    io::{self, BufRead, Read, Seek, SeekFrom},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
    process::{Command, Stdio},
};
fn guard(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::ErrorKind::InvalidData.into())
    }
}
fn cmd(bin: &str) -> Command {
    let mut c = Command::new(bin);
    c.env_clear()
        .env("PATH", "/usr/bin:/usr/sbin")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    c
}
fn header_size(buf: &[u8; 44]) -> io::Result<u64> {
    let n = u32::from_le_bytes(buf[8..12].try_into().unwrap());
    guard(
        buf.starts_with(b"ANDROID!")
            && buf[40..44] == 4u32.to_le_bytes()
            && (1_048_576..=134_217_728).contains(&n),
    )?;
    Ok(n as u64)
}
fn regular(path: &Path) -> io::Result<()> {
    let m = path.symlink_metadata()?;
    guard(m.is_file() && m.uid() == 0 && m.mode() & 0o022 == 0 && m.len() <= 150_000_000)
}
fn kernel(restore: bool) -> io::Result<String> {
    let release = crate::read("/proc/sys/kernel/osrelease");
    guard(
        !release.is_empty()
            && release.starts_with(|c: char| c.is_ascii_digit())
            && release
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".-_".contains(&b)),
    )?;
    let dir = format!("/usr/lib/modules/{release}");
    let source = format!("/usr/lib/senemos/kernel-updates/{release}/linux.img");
    let target = format!("{dir}/vmlinuz");
    for path in [&dir, source.rsplit_once('/').unwrap().0] {
        let p = Path::new(path);
        guard(
            p.canonicalize()? == p && p.metadata()?.uid() == 0 && p.metadata()?.mode() & 0o022 == 0,
        )?;
    }
    regular(Path::new(&source))?;
    let mut child = cmd("/usr/bin/rpm")
        .args(["-q", "--dump", "-f", &source])
        .stdout(Stdio::piped())
        .spawn()?;
    let mut image_hash = String::new();
    let mut kernel_hash = String::new();
    for line in io::BufReader::new(child.stdout.take().unwrap())
        .lines()
        .map_while(Result::ok)
    {
        let mut row = line.split_whitespace();
        let Some(path) = row.next() else { continue };
        if path == source || path == target {
            let digest = row.nth(2).unwrap_or_default();
            if path == source {
                image_hash = digest.into()
            } else {
                kernel_hash = digest.into()
            }
        }
    }
    guard(child.wait()?.success() && kernel_hash.len() == 64 && image_hash.len() == 64)?;
    let mut image = File::open(source)?;
    guard(crate::images::digest(&mut image)? == image_hash)?;
    let mut header = [0u8; 44];
    image.rewind()?;
    image.read_exact(&mut header)?;
    let len = header_size(&header)?;
    guard(len + 4096 <= image.metadata()?.len())?;
    let dst = Path::new(&target);
    if dst.try_exists()? {
        regular(dst)?;
        if crate::images::digest(&mut File::open(dst)?)? == kernel_hash {
            return Ok(format!("OK\n{release}\nvmlinuz · SHA-256 OK"));
        }
    }
    if !restore {
        return Ok(format!("FAIL\n{release}\nvmlinuz · SHA-256 !"));
    }
    crate::maintenance::resources()?;
    let tmp = format!("{dir}/.uke-vmlinuz.partial");
    let mut file = File::options()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(&tmp)?;
    let result = (|| {
        image.seek(SeekFrom::Start(4096))?;
        guard(io::copy(&mut image.take(len), &mut file)? == len)?;
        file.sync_all()?;
        guard(crate::images::digest(&mut file)? == kernel_hash)?;
        if dst.try_exists()? {
            fs::hard_link(dst, format!("{dir}/vmlinuz.uke-old"))?;
        }
        fs::rename(&tmp, dst)?;
        File::open(dir)?.sync_all()?;
        Ok(format!("OK\n{release}\nvmlinuz · SHA-256 OK"))
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}
pub fn request(op: u8) -> io::Result<String> {
    if op == 15 || op == 16 {
        return kernel(op == 16);
    }
    guard(matches!(op, 13 | 14))?;
    let mut result = Vec::new();
    let mut good = true;
    if op == 13 {
        let dnf = crate::maintenance::launch(10)?.starts_with("OK\n");
        good &= dnf;
        result.push(format!("DNF  {}", if dnf { "OK" } else { "!" }));
    }
    for name in ["bash", "coreutils", "rpm", "dnf5"] {
        let ok = cmd("/usr/bin/rpm")
            .args(["-V", "--noscripts", "--nodeps", name])
            .stdout(Stdio::null())
            .status()?
            .success();
        result.push(format!("{name}  {}", if ok { "OK" } else { "!" }));
        good &= ok;
    }
    Ok(format!(
        "{}\n{}",
        if good { "OK" } else { "FAIL" },
        result.join("   ·   ")
    ))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn require_android_v4() {
        let mut h = [0; 44];
        h[..8].copy_from_slice(b"ANDROID!");
        h[8..12].copy_from_slice(&95189504u32.to_le_bytes());
        assert!(header_size(&h).is_err());
        h[40] = 4;
        assert_eq!(header_size(&h).unwrap(), 95189504);
        h[11] = 255;
        assert!(header_size(&h).is_err());
    }
}

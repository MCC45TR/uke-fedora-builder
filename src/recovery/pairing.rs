// SPDX-License-Identifier: MIT
// Only a bare Ed25519 key can cross the on-panel confirmation boundary.
// The fingerprint covers the OpenSSH wire-format blob, not its textual form.
use std::{
    fs,
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::Path,
};
#[link(name = "crypto")]
unsafe extern "C" {
    fn EVP_DecodeBlock(out: *mut u8, data: *const u8, len: i32) -> i32;
    fn EVP_EncodeBlock(out: *mut u8, data: *const u8, len: i32) -> i32;
    fn SHA256(data: *const u8, n: usize, out: *mut u8) -> *mut u8;
}
pub(crate) fn fingerprint(line: &str) -> Option<String> {
    let body = line.strip_prefix("ssh-ed25519 ")?;
    if body.len() != 68
        || !body
            .bytes()
            .all(|v| v.is_ascii_alphanumeric() || b"+/".contains(&v))
    {
        return None;
    }
    let mut raw = [0u8; 54];
    if unsafe { EVP_DecodeBlock(raw.as_mut_ptr(), body.as_ptr(), 68) } != 51
        || &raw[..19] != b"\0\0\0\x0bssh-ed25519\0\0\0\x20"
        || raw[19..51] == [0; 32]
    {
        return None;
    }
    let mut hash = [0u8; 32];
    if unsafe { SHA256(raw.as_ptr(), 51, hash.as_mut_ptr()) }.is_null() {
        return None;
    }
    let mut out = [0u8; 45];
    if unsafe { EVP_EncodeBlock(out.as_mut_ptr(), hash.as_ptr(), 32) } != 44 {
        return None;
    }
    Some(format!("SHA256:{}", std::str::from_utf8(&out[..43]).ok()?))
}
pub(super) const VOLATILE: &str = "/run/uke-recovery-login.pub";
fn write_new(path: &Path, line: &str, mode: u32) -> io::Result<()> {
    let mut f = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(mode)
        .open(path)?;
    writeln!(f, "{line}")?;
    f.sync_all()
}
fn save(home: &str, uid: u32, line: &str) -> io::Result<()> {
    let dir = Path::new(home).join(".ssh");
    if !dir.try_exists()? {
        fs::DirBuilder::new().mode(0o700).create(&dir)?;
    }
    for p in [Path::new(home), dir.as_path()] {
        let m = p.symlink_metadata()?;
        if !m.is_dir() || m.uid() != uid || m.mode() & 0o022 != 0 {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
    }
    // Never replace either an existing Recovery file or a normal login key.
    write_new(&dir.join("uke_recovery_keys"), line, 0o600)?;
    fs::File::open(dir)?.sync_all()
}
pub(crate) fn install(user: &str, line: &str, persist: bool) -> io::Result<String> {
    let hash = fingerprint(line).ok_or(io::ErrorKind::InvalidInput)?;
    let passwd = fs::read_to_string("/etc/passwd")?;
    let (uid, home) = super::account(&passwd, user)?;
    let gid = passwd
        .lines()
        .find(|s| s.split(':').next() == Some(user))
        .and_then(|s| s.split(':').nth(3)?.parse::<u32>().ok())
        .filter(|&g| g > 0)
        .ok_or(io::ErrorKind::InvalidInput)?;
    if persist {
        // This broker is single-threaded. All operations inside the home
        // directory run as the authenticated account, never as root.
        unsafe extern "C" {
            fn fork() -> i32;
            fn setgroups(n: usize, p: *const u32) -> i32;
            fn setgid(g: u32) -> i32;
            fn setuid(u: u32) -> i32;
            fn _exit(code: i32) -> !;
            fn waitpid(pid: i32, status: *mut i32, flags: i32) -> i32;
        }
        let pid = unsafe { fork() };
        if pid < 0 {
            return Err(io::Error::last_os_error());
        }
        if pid == 0 {
            let ok = unsafe {
                setgroups(0, std::ptr::null()) == 0 && setgid(gid) == 0 && setuid(uid) == 0
            };
            let rc = if !ok {
                1
            } else {
                match save(home, uid, line) {
                    Ok(()) => 0,
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => 2,
                    _ => 1,
                }
            };
            unsafe { _exit(rc) }
        }
        let mut code = 0;
        if unsafe { waitpid(pid, &mut code, 0) } != pid || code != 0 {
            return Err(if code == 512 {
                io::ErrorKind::AlreadyExists
            } else {
                io::ErrorKind::PermissionDenied
            }
            .into());
        }
        if super::check_keys(uid, home)? != ".ssh/uke_recovery_keys" {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        if Path::new(VOLATILE).try_exists()? {
            fs::remove_file(VOLATILE)?;
        }
    } else {
        let temp = Path::new("/run/.uke-recovery-login.tmp");
        write_new(temp, line, 0o644)?;
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(temp, fs::Permissions::from_mode(0o644))?;
        fs::rename(temp, VOLATILE)?;
    }
    Ok(hash)
}
#[test]
fn only_one_bare_ed25519_key() {
    let line = concat!(
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB"
    );
    assert_eq!(line.len(), 80);
    assert!(fingerprint(line).unwrap().starts_with("SHA256:"));
    for s in [
        "",
        "ssh-ed25519 AAAA",
        "ssh-rsa AAAAA",
        &format!("{line}\n{line}"),
        &format!("command=x {line}"),
        &format!("{line} comment"),
    ] {
        assert!(fingerprint(s).is_none())
    }
}

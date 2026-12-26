// SPDX-License-Identifier: MIT
use crate::read;
use std::{
    ffi::CString,
    fs, io,
    os::{fd::AsRawFd, unix::net::UnixStream},
    path::Path,
    process::{Command, Stdio},
};
const POLICY: &str = "/system/var/lib/uke-usb-policy/options";
fn deny() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}
fn allowed(policy: Option<&str>) -> bool {
    matches!(policy, None | Some("00"))
}
pub(super) fn permission() -> bool {
    let policy = match fs::read_to_string(POLICY) {
        Ok(p) => Some(p),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(_) => return false,
    };
    allowed(policy.as_deref().map(str::trim))
        && !Path::new("/run/uke-usb-policy/original")
            .try_exists()
            .unwrap_or(true)
}
pub(super) fn dry() -> bool {
    let Ok(mut cmd) = Command::new("/usr/bin/ukectl")
        .env_clear()
        .env("PATH", "/usr/bin:/usr/sbin")
        .args(["charge", "protection-status", "--json"])
        .stdout(Stdio::piped())
        .spawn()
    else {
        return false;
    };
    let ok = Command::new("/usr/bin/jq")
        .env_clear()
        .args([
            "-e",
            ".fresh and .faults==0 and .reported_moisture==false and .wet_latched==false",
        ])
        .stdin(cmd.stdout.take().unwrap())
        .stdout(Stdio::null())
        .status()
        .is_ok_and(|s| s.success());
    cmd.wait().is_ok_and(|s| s.success()) && ok
}

pub struct Link(pub UnixStream);
impl Link {
    pub fn fd(&self) -> i32 {
        self.0.as_raw_fd()
    }
}
pub struct Identity {
    pub uid: u32,
    pub gid: u32,
    pub home: CString,
}
pub fn account_at(name: &str, root: &Path) -> io::Result<Identity> {
    let data = fs::read_to_string(root.join("etc/passwd"))?;
    let mut matches = data
        .lines()
        .map(|s| s.split(':').collect::<Vec<_>>())
        .filter(|s| s.len() == 7 && s[0] == name);
    let p = matches.next().ok_or_else(deny)?;
    let uid = p[2].parse().map_err(|_| deny())?;
    let gid = p[3].parse().map_err(|_| deny())?;
    if matches.next().is_some()
        || !(1000..65534).contains(&uid)
        || gid == 0
        || p[5] != format!("/home/{name}")
        || name.contains('/')
        || name == ".."
        || name == "."
    {
        return Err(deny());
    }
    use std::os::unix::fs::MetadataExt;
    let home = root.join(&p[5][1..]);
    if home.canonicalize()? != home
        || !home.is_dir()
        || home.metadata()?.uid() != uid
        || read("/proc/self/mountinfo").lines().any(|l| {
            l.split_whitespace()
                .nth(4)
                .is_some_and(|m| m.starts_with("/home/"))
        })
    {
        return Err(deny());
    }
    Ok(Identity {
        uid,
        gid,
        home: CString::new(home.as_os_str().as_encoded_bytes()).map_err(|_| deny())?,
    })
}
#[test]
fn locked_usb_policy() {
    assert!(allowed(None) && allowed(Some("00")));
    for s in ["10", "01", "11", "", "unknown"] {
        assert!(!allowed(Some(s)))
    }
}

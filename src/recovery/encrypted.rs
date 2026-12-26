// SPDX-License-Identifier: MIT
// Offline only. Never open a mapping over an active Fedora system.
use std::{
    fs::File,
    io::{Read, Write},
    path::Path,
    process::{Command, Stdio},
};
const MAPPER: &str = "/dev/mapper/uke-recovery";
pub fn luks(dev: &str) -> bool {
    let mut header = [0; 8];
    File::open(dev)
        .and_then(|mut f| f.read_exact(&mut header))
        .is_ok()
        && header == *b"LUKS\xba\xbe\0\x02"
}
pub fn open(dev: &str, pass: &[u8]) -> bool {
    if std::process::id() != 1
        || pass.is_empty()
        || pass.len() > 256
        || crate::partition().as_deref() != Some(dev)
        || !luks(dev)
        || Path::new(MAPPER).symlink_metadata().is_ok()
    {
        return false;
    }
    let Ok(mut child) = Command::new("/bin/cryptsetup")
        .env_clear()
        .env("PATH", "/bin")
        .args([
            "open",
            "--type",
            "luks2",
            "--readonly",
            "--disable-external-tokens",
            "--tries",
            "1",
            "--key-file",
            "-",
            dev,
            "uke-recovery",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    let sent = child
        .stdin
        .take()
        .is_some_and(|mut input| input.write_all(pass).is_ok());
    if !child.wait().is_ok_and(|s| s.success()) {
        return false;
    }
    if sent && crate::installed(MAPPER) {
        return true;
    }
    crate::run("/bin/cryptsetup", &["close", "uke-recovery"]);
    false
}
pub fn mapping() -> String {
    MAPPER.into()
}
#[test]
fn never_opens_on_fedora() {
    assert!(!open("/dev/null", b"fixture"));
    assert!(!luks("/dev/null"));
}

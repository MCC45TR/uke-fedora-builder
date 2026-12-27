// SPDX-License-Identifier: MIT
//! Late PID 1 handoff after the pinned UFS and display modules are ready.
//! Only the signed userspace tree is overlaid. Device nodes, mounts, module
//! lists, provisioning keys and firmware stay with the original boot stage.
use super::{
    compose,
    runtime_ab::{self, Runtime},
    runtime_rpm::{self, Version},
};
use std::{
    ffi::CString,
    fs::{self, File, Permissions},
    io::{self, Write},
    os::unix::{
        fs::{symlink, OpenOptionsExt, PermissionsExt},
        process::CommandExt,
    },
    path::Path,
    process::Command,
};

const ROOT: &str = "/.uke-runtime";
const MOUNTS: [&str; 7] = [
    "/guest",
    "/bin",
    "/etc/mke2fs.conf",
    "/font.ttf",
    "/lib/ld-linux-aarch64.so.1",
    "/lib64",
    "/init",
];
fn error() -> io::Error {
    io::Error::other("Invalid Recovery runtime archive")
}
struct Entry<'a> {
    path: &'a str,
    mode: u32,
    bytes: &'a [u8],
}
fn entry<'a>(archive: &mut &'a [u8]) -> Option<Entry<'a>> {
    let h = archive.get(..110)?;
    if !h.starts_with(b"070701") {
        return None;
    }
    let number = |i| usize::from_str_radix(std::str::from_utf8(&h[i..i + 8]).ok()?, 16).ok();
    let mode = number(14)? as u32;
    let len = number(54)?;
    let n = number(94)?;
    if !(2..=1024).contains(&n) {
        return None;
    }
    let path = std::str::from_utf8(archive.get(110..110 + n)?.strip_suffix(&[0])?).ok()?;
    let pos = (110 + n).next_multiple_of(4);
    let bytes = archive.get(pos..pos + len)?;
    *archive = archive.get((pos + len).next_multiple_of(4)..)?;
    Some(Entry { path, mode, bytes })
}
// The first newc may contain only the kernel console. The capability file
// sorts immediately after "." in the next archive. Never search file data.
pub(super) fn base_marker(mut archive: &[u8]) -> io::Result<Option<Version>> {
    for _ in 0..8 {
        let e = entry(&mut archive).ok_or_else(error)?;
        match e.path {
            "dev" | "dev/console" | "." => (),
            "TRAILER!!!" => {
                while let Some(rest) = archive.strip_prefix(&[0]) {
                    archive = rest
                }
            }
            ".uke-runtime-base" if e.mode & 0o170000 == 0o100000 => {
                let line = std::str::from_utf8(e.bytes).map_err(|_| error())?;
                let version = line
                    .strip_prefix("UKE-RUNTIME-V1 ")
                    .and_then(|v| v.strip_suffix('\n'))
                    .ok_or_else(error)?;
                let v = runtime_rpm::version(version)?;
                return if v >= [3, 22, 0] {
                    Ok(Some(v))
                } else {
                    Err(error())
                };
            }
            _ => return Ok(None),
        }
    }
    Err(error())
}

fn unpack(mut archive: &[u8], root: Option<&Path>) -> io::Result<()> {
    let mut seen = std::collections::BTreeSet::new();
    let mut init = None;
    let mut guest = None;
    for _ in 0..2048 {
        let Entry { path, mode, bytes } = entry(&mut archive).ok_or_else(error)?;
        if path == "TRAILER!!!" {
            if !bytes.is_empty()
                || archive.iter().any(|&x| x != 0)
                || init.is_none()
                || init != guest
                || MOUNTS.iter().any(|p| !seen.contains(&p[1..]))
            {
                return Err(error());
            }
            return Ok(());
        }
        if path.split('/').any(|p| matches!(p, "" | "." | ".."))
            || path.contains('\0')
            || !seen.insert(path)
        {
            return Err(error());
        }
        if !matches!(
            path,
            "init" | "font.ttf" | "etc" | "etc/mke2fs.conf" | "lib" | "lib/ld-linux-aarch64.so.1"
        ) && !matches!(path.split('/').next(), Some("bin" | "guest" | "lib64"))
        {
            continue;
        }
        let dst = root.map(|r| r.join(path));
        let perms = if path == "init" { 0o700 } else { mode & 0o777 };
        match mode & 0o170000 {
            0o040000 if bytes.is_empty() => {
                if let Some(p) = dst {
                    fs::create_dir(&p)?;
                    fs::set_permissions(p, Permissions::from_mode(perms))?
                }
            }
            0o100000 => {
                if matches!(path, "init" | "guest/usr/bin/uke-guest-shell") {
                    if !bytes.starts_with(b"\x7fELF\x02\x01")
                        || bytes.get(18..20) != Some(&[183, 0])
                        || mode & 0o100 == 0
                    {
                        return Err(error());
                    }
                    if path == "init" {
                        init = Some(bytes)
                    } else {
                        guest = Some(bytes)
                    }
                }
                if let Some(p) = dst {
                    let mut f = File::options()
                        .write(true)
                        .create_new(true)
                        .mode(0o600)
                        .open(p)?;
                    f.write_all(bytes)?;
                    f.set_permissions(Permissions::from_mode(perms))?;
                }
            }
            0o120000
                if matches!(
                    (path, bytes),
                    ("bin/modprobe", b"kmod") | ("guest/usr/sbin", b"bin")
                ) =>
            {
                if let Some(p) = dst {
                    symlink(std::str::from_utf8(bytes).map_err(|_| error())?, p)?
                }
            }
            _ => return Err(error()),
        }
    }
    Err(error())
}
pub(super) fn validate(r: &Runtime) -> io::Result<()> {
    unpack(&compose::unzstd(&r.data)?, None)
}
fn install(r: Runtime) -> io::Result<()> {
    let root = Path::new(ROOT);
    fs::create_dir(root)?;
    fs::set_permissions(root, Permissions::from_mode(0o700))?;
    let mut mounted = Vec::new();
    let result = (|| {
        unpack(&compose::unzstd(&r.data)?, Some(root))?;
        drop(r);
        File::create_new(root.join("activated"))?;
        for path in MOUNTS {
            if !super::mount_fs(&format!("{ROOT}{path}"), path, "", 4096, "") {
                return Err(io::Error::last_os_error());
            }
            mounted.push(path);
        }
        Err(Command::new("/init").arg("--runtime-v1").exec())
    })();
    for path in mounted.into_iter().rev() {
        if unsafe { super::umount(CString::new(path).unwrap().as_ptr()) } != 0 {
            super::abort_start("E_RUNTIME_MOUNT");
        }
    }
    let _ = fs::remove_dir_all(root);
    result
}
pub(super) fn activate() -> io::Result<()> {
    if !Path::new("/.uke-runtime-base").is_file() {
        return Ok(());
    }
    let slot = super::observed(
        &super::read("/proc/cmdline"),
        &super::read("/proc/bootconfig"),
    );
    let runtime = match slot {
        1 | 2 => runtime_ab::boot_payload(slot as usize - 1)?,
        // A boot without a reliable suffix can run only a common runtime.
        _ => match (runtime_ab::boot_payload(0)?, runtime_ab::boot_payload(1)?) {
            (None, None) => None,
            (Some(a), Some(b)) if a.same(&b) => Some(a),
            _ => return Err(io::Error::other("No common A/B runtime")),
        },
    };
    if let Some(r) = runtime {
        install(r)?
    }
    Ok(())
}

#[test]
fn base_capability_is_a_file_not_an_embedded_string() {
    let mut a = compose::Newc::default();
    a.dir(".", 0o711);
    a.file(".uke-runtime-base", 0o600, b"UKE-RUNTIME-V1 3.22.0\n");
    let archive = a.finish();
    assert_eq!(base_marker(&archive).unwrap(), Some([3, 22, 0]));
    let mut b = compose::Newc::default();
    b.file("init", 0o700, &archive);
    assert_eq!(base_marker(&b.finish()).unwrap(), None);
    for i in 0..archive.len() {
        let _ = base_marker(&archive[..i]);
    }
}
#[test]
fn reject_partial_and_unsafe_runtime() {
    for path in ["../init", "/init", "guest/../bin", "guest//usr", "init"] {
        let mut archive = compose::Newc::default();
        archive.file(path, 0o700, b"invalid");
        assert!(unpack(&archive.finish(), None).is_err())
    }
}

#[cfg(test)]
pub(super) fn extract_fixture(r:&Runtime,root:&Path) {
    fs::create_dir(root).unwrap();
    unpack(&compose::unzstd(&r.data).unwrap(),Some(root)).unwrap()
}

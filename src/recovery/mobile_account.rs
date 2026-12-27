// One-shot touchscreen enrollment for an explicitly marked, fresh Mobile root.
use crate::{auth, repair, usb, Backend, ROOT};
use std::{
    ffi::CStr,
    fs::{self, File},
    io::{self, Write},
    os::unix::fs::MetadataExt,
    path::Path,
};

const DIR: &str = "etc/uke-mobile-enrollment";

fn valid(name: &str) -> bool {
    (1..=31).contains(&name.len())
        && name.as_bytes()[0].is_ascii_lowercase()
        && name
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || b"_-".contains(&c))
        && !matches!(
            name,
            "root"
                | "daemon"
                | "bin"
                | "wheel"
                | "nobody"
                | "recovery"
                | "systemd"
                | "sshd"
                | "dbus"
        )
}
fn marked(root: &Path) -> io::Result<bool> {
    let dir = root.join(DIR);
    let folder = dir.symlink_metadata()?;
    if !folder.is_dir()
        || folder.uid() != 0
        || folder.gid() != 0
        || folder.mode() & 0o7777 != 0o700
        || dir.canonicalize()? != dir
        || fs::read_dir(&dir)?.count() != 1
    {
        return Ok(false);
    }
    let file = dir.join("pending");
    let meta = file.symlink_metadata()?;
    Ok(meta.is_file()
        && meta.nlink() == 1
        && meta.uid() == 0
        && meta.gid() == 0
        && meta.mode() & 0o7777 == 0o600
        && meta.len() == 14
        && fs::read(&file)? == b"uke-mobile-v1\n")
}
fn fresh(root: &Path, name: &str) -> bool {
    marked(root).unwrap_or(false)
        && auth::fresh_accounts(root, name).is_some()
        && (name.is_empty()
            || root
                .join("home")
                .join(name)
                .symlink_metadata()
                .is_err_and(|e| e.kind() == io::ErrorKind::NotFound))
}
pub(super) fn pending(b: &Backend) -> bool {
    b.standalone()
        && !b.guest_active
        && !b.sharing
        && !b.network_active
        && b.serial.is_none()
        && b.fs_job.is_none()
        && b.file_user.is_none()
        && !b.file_rw
        && b.device.as_ref().is_some_and(|dev| {
            crate::partition().as_ref() == Some(dev)
                && repair::correct_root(dev)
                && fresh(Path::new(ROOT), "")
        })
}
fn submit(root: &Path, name: &str, hash: &[u8]) -> io::Result<()> {
    let dir = root.join(DIR);
    let dest = File::open(&dir)?;
    let mut f = usb::temporary(&dir)?;
    writeln!(f, "{name}")?;
    f.write_all(hash)?;
    f.write_all(b"\n")?;
    usb::publish(&f, &dest, "request")?;
    dest.sync_all()
}
pub(super) fn enroll(b: &mut Backend, name: &str, key: &CStr) -> i32 {
    let root = Path::new(ROOT);
    if !valid(name) || !pending(b) || !fresh(root, name) {
        return 13;
    }
    let Some(dev) = b.device.clone() else {
        return 13;
    };
    let ok = auth::mobile_verifier(key, |hash| {
        if unsafe { crate::umount(c"/system".as_ptr()) } != 0 {
            return false;
        }
        let mut saved = false;
        let detached = if crate::volume::mount(&dev, 14) {
            saved = repair::checked_root(&dev, true)
                && crate::partition().as_ref() == Some(&dev)
                && fresh(root, name)
                && submit(root, name, hash).is_ok();
            unsafe { crate::umount(c"/system".as_ptr()) == 0 }
        } else {
            true
        };
        if !detached || !crate::installed(&dev) {
            b.layout_frozen = true;
            b.device = None;
            return false;
        }
        saved
    });
    if ok {
        0
    } else {
        30
    }
}
#[test]
fn mobile_name_and_local_only() {
    assert!(valid("ada_90-a"));
    for name in [
        "", "-a", "root", "wheel", "../a", "A", "a:b", "a\n", "π", "1234",
    ] {
        assert!(!valid(name))
    }
    let mut b = Backend {
        touched: true,
        ..Default::default()
    };
    assert!(!pending(&b));
    assert_eq!(enroll(&mut b, "ada", c"test-1234567"), 13);
}

#[test]
#[ignore = "requires a private root user namespace"]
fn mobile_request_is_single_use() {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let root = std::env::temp_dir().join(format!("uke-first-user-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let dir = root.join(DIR);
    fs::create_dir_all(&dir).unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let etc = root.join("etc");
    fs::create_dir(etc.join("sudoers.d")).unwrap();
    fs::write(
        etc.join("sudoers"),
        "root ALL=(ALL) ALL\n%wheel ALL=(ALL) ALL\n#includedir /etc/sudoers.d\n",
    )
    .unwrap();
    fs::write(etc.join("passwd"), "root:x:0:0::/root:/bin/bash\n").unwrap();
    fs::write(etc.join("group"), "wheel:x:10:\n").unwrap();
    fs::write(etc.join("shadow"), "root:!!:::::::\n").unwrap();
    assert!(!fresh(&root, "ada"));
    fs::write(dir.join("pending"), b"uke-mobile-v1\n").unwrap();
    fs::set_permissions(dir.join("pending"), fs::Permissions::from_mode(0o600)).unwrap();
    assert!(fresh(&root, "ada"));
    assert!(auth::mobile_verifier(c"test-1234567", |h| submit(
        &root, "ada", h
    )
    .is_ok()));
    assert!(!fresh(&root, "ada"));
    assert!(submit(&root, "other", b"other").is_err());
    let request = dir.join("request");
    assert!(fs::read(&request).unwrap().starts_with(b"ada\n$y$"));
    fs::remove_file(&request).unwrap();
    fs::write(
        etc.join("passwd"),
        "root:x:0:0::/root:/bin/bash\nother:x:1001:1001::/home/other:/bin/bash\n",
    )
    .unwrap();
    assert!(!fresh(&root, "ada"));
    fs::rename(dir.join("pending"), etc.join("real")).unwrap();
    symlink("../real", dir.join("pending")).unwrap();
    assert!(!marked(&root).unwrap());
    fs::remove_dir_all(root).unwrap();
}

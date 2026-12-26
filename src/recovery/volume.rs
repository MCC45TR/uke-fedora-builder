// SPDX-License-Identifier: MIT
// The sole internal Linux target has already been selected by partition().
// A Btrfs subvolume has an anonymous st_dev, so verify the backing device
// separately using the filesystem UUID and the kernel's live member list.
use crate::{mount_fs, read, ROOT};
use std::{
    fs,
    os::unix::fs::{FileExt, MetadataExt},
    path::Path,
};
fn single(buf: &[u8; 144]) -> Option<String> {
    if &buf[64..72] != b"_BHRfS_M"
        || buf[48..56] != 65536u64.to_le_bytes()
        || buf[136..144] != 1u64.to_le_bytes()
        || buf[32..48] == [0; 16]
    {
        return None;
    }
    let mut uuid = String::new();
    for (i, n) in buf[32..48].iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            uuid.push('-')
        }
        uuid.push_str(&format!("{n:02x}"));
    }
    Some(uuid)
}
fn uuid(dev: &str) -> Option<String> {
    let mut header = [0; 144];
    fs::File::open(dev)
        .ok()?
        .read_exact_at(&mut header, 65536)
        .ok()?;
    single(&header)
}
pub fn btrfs(dev: &str) -> bool {
    let Some(id) = uuid(dev) else { return false };
    let Ok(mut entries) = fs::read_dir(format!("/sys/fs/btrfs/{id}/devices")) else {
        return false;
    };
    let Some(Ok(member)) = entries.next() else {
        return false;
    };
    let Ok(device) =
        fs::canonicalize(Path::new("/sys/class/block").join(dev.trim_start_matches("/dev/")))
    else {
        return false;
    };
    entries.next().is_none()
        && member.path().canonicalize().is_ok_and(|p| p == device)
        && read("/proc/self/mountinfo").lines().any(|l| {
            l.split_whitespace().nth(4) == Some(ROOT)
                && l.split_once(" - ")
                    .is_some_and(|(_, s)| s.split_whitespace().take(2).eq(["btrfs", dev]))
        })
}
pub fn mount(dev: &str, flags: usize) -> bool {
    let ro = flags & 1 != 0;
    if mount_fs(dev, ROOT, "ext4", flags, if ro { "noload" } else { "" }) {
        if fs::metadata(ROOT)
            .is_ok_and(|m| fs::symlink_metadata(dev).is_ok_and(|d| d.rdev() == m.dev()))
        {
            return true;
        }
    } else {
        if uuid(dev).is_none()
            || !mount_fs(
                dev,
                ROOT,
                "btrfs",
                flags,
                if ro { "nologreplay" } else { "" },
            )
        {
            return false;
        }
        if btrfs(dev) {
            return true;
        }
    }
    unsafe {
        crate::umount(c"/system".as_ptr());
    }
    false
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn require_single_member() {
        let mut h = [0; 144];
        h[64..72].copy_from_slice(b"_BHRfS_M");
        h[50] = 1;
        h[32] = 1;
        assert!(single(&h).is_none());
        h[136] = 1;
        assert_eq!(single(&h).unwrap(), "01000000-0000-0000-0000-000000000000");
        h[136] = 2;
        assert!(single(&h).is_none());
    }
}

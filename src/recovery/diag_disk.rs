// SPDX-License-Identifier: MIT
//! Inventory from kernel metadata. Only the already identified Fedora root
//! may be probed for a signature. Never open a supplied path or list UUIDs.
use super::{bounded, invalid, io, observed, paths, read, word};
use std::{collections::BTreeMap, os::unix::fs::FileExt};

fn mounts(text: &str) -> BTreeMap<String, (String, String, String)> {
    let mut result = BTreeMap::new();
    for line in text.lines() {
        let Some((left, right)) = line.split_once(" - ") else {
            continue;
        };
        let f: Vec<_> = left.split_whitespace().collect();
        let Some(kind) = right.split_whitespace().next().filter(|k| word(k)) else {
            continue;
        };
        if f.len() < 6 || !word(f[2]) {
            continue;
        }
        let target = match f[4] {
            "/" | "/sys" | "/proc" | "/dev" | "/dev/pts" | "/run" | "/tmp" | "/system" | "/usb"
            | "/sys/kernel/debug" | "/sys/fs/pstore" => f[4],
            _ => "[private]",
        };
        let mode = if f[5].split(',').any(|opt| opt == "ro") {
            "ro"
        } else {
            "rw"
        };
        let item = result
            .entry(f[2].into())
            .or_insert((kind.into(), target.into(), mode.into()));
        if item.1 == "[private]" && target != "[private]" {
            *item = (kind.into(), target.into(), mode.into());
        }
    }
    result
}
fn magic(head: &[u8], superblock: &[u8]) -> Option<&'static str> {
    if head.starts_with(b"LUKS\xba\xbe") {
        Some("crypto_LUKS")
    } else if head.starts_with(b"XFSB") {
        Some("xfs")
    } else if head.get(1024..1028) == Some(b"\x10\x20\xf5\xf2") {
        Some("f2fs")
    } else if head.get(1080..1082) == Some(b"\x53\xef") {
        let bits = u32::from_le_bytes(head.get(1120..1124)?.try_into().ok()?);
        Some(if bits & 0x40 != 0 {
            "ext4"
        } else {
            "ext-family"
        })
    } else if superblock.get(64..72) == Some(b"_BHRfS_M") {
        Some("btrfs")
    } else {
        None
    }
}
fn root_type(uevent: &str) -> Option<&'static str> {
    let label = uevent
        .lines()
        .find_map(|s| s.strip_prefix("PARTNAME="))
        .filter(|s| matches!(*s, "linux" | "userdata"))?;
    let file = crate::probes::block(label).ok()?;
    let mut head = [0u8; 4096];
    file.read_exact_at(&mut head, 0).ok()?;
    if let Some(ty) = magic(&head, &[]) {
        return Some(ty);
    }
    let mut sb = [0u8; 4096];
    file.read_exact_at(&mut sb, 65536).ok()?;
    magic(&head, &sb)
}
fn size(sectors: &str) -> Option<u64> {
    sectors.parse::<u64>().ok()?.checked_mul(512)
}
fn node(path: &str) -> io::Result<&str> {
    path.strip_prefix("/dev/")
        .filter(|n| word(n))
        .ok_or_else(invalid)
}
pub(super) fn inspect(a: &[&str]) -> io::Result<String> {
    let selected = match a {
        ["findmnt"] => {
            return Ok(observed(
                mounts(&bounded("/proc/self/mountinfo"))
                    .into_iter()
                    .map(|(dev, (kind, target, mode))| format!("{target} {dev} {kind} {mode}"))
                    .collect(),
            ))
        }
        ["lsblk", "-f"] | ["blkid"] | ["fdisk", "-l"] | ["parted", "print"] => None,
        ["fdisk", "-l", dev] | ["parted", dev, "print"] => {
            node(dev)?;
            return crate::partition::inspection::run(&["partition", "export", dev], &mut None);
        }
        ["blockdev", "--getsize64", dev] | ["blkid", dev] => Some(node(dev)?),
        _ => return Err(invalid()),
    };
    let types = matches!(a[0], "lsblk" | "blkid");
    let root = if types { crate::partition() } else { None };
    let table = mounts(&bounded("/proc/self/mountinfo"));
    let mut rows = vec![];
    for p in paths("/sys/class/block") {
        let Some(name) = p.file_name().and_then(|s| s.to_str()).filter(|s| word(s)) else {
            continue;
        };
        if selected.is_some_and(|s| s != name) {
            continue;
        }
        let Some(bytes) = size(&read(p.join("size"))) else {
            continue;
        };
        if a[0] == "blockdev" {
            return Ok(bytes.to_string());
        }
        let id = read(p.join("dev"));
        let ro = read(p.join("ro"));
        if !types {
            let start = read(p.join("start")).parse::<u64>().unwrap_or(0);
            rows.push(format!(
                "/dev/{name} {id} start_512={start} bytes={bytes} ro={ro}"
            ));
            continue;
        }
        let dev = format!("/dev/{name}");
        let (kind, target) = if let Some((ty, mp, _)) = table.get(&id) {
            (ty.as_str(), mp.as_str())
        } else if root.as_deref() == Some(dev.as_str()) {
            (root_type(&read(p.join("uevent"))).unwrap_or("?"), "-")
        } else {
            ("?", "-")
        };
        if a[0] == "blkid" {
            if kind != "?" || selected.is_some() {
                rows.push(format!("{dev} TYPE={kind}"));
            }
        } else {
            rows.push(format!(
                "{dev} {id} bytes={bytes} ro={ro} type={kind} mount={target}"
            ));
        }
    }
    if selected.is_some() && rows.is_empty() {
        return Err(io::Error::other("block device unavailable"));
    }
    Ok(observed(rows))
}

#[test]
fn signature_and_size_checks() {
    let mut head = [0u8; 4096];
    let mut sb = [0u8; 4096];
    assert_eq!(magic(&head, &sb), None);
    sb[64..72].copy_from_slice(b"_BHRfS_M");
    assert_eq!(magic(&head, &sb), Some("btrfs"));
    head[1080..1082].copy_from_slice(b"\x53\xef");
    head[1120] = 64;
    assert_eq!(magic(&head, &sb), Some("ext4"));
    head[..6].copy_from_slice(b"LUKS\xba\xbe");
    assert_eq!(magic(&head, &sb), Some("crypto_LUKS"));
    assert_eq!(size("2048"), Some(1 << 20));
    assert_eq!(size(&u64::MAX.to_string()), None);
    assert!(inspect(&["blockdev", "--setro", "/dev/sda"]).is_err());
    assert!(inspect(&["blkid", "/dev/../etc/shadow"]).is_err());
}
#[test]
fn mount_privacy() {
    let f=mounts("1 0 8:1 / /system ro,relatime - ext4 /dev/sda1 ro\n2 0 8:2 / /home/private rw - btrfs /dev/sda2 rw,subvol=/home/private");
    assert_eq!(f["8:1"], ("ext4".into(), "/system".into(), "ro".into()));
    assert_eq!(f["8:2"].1, "[private]");
    assert!(!format!("{f:?}").contains("/home/"));
}

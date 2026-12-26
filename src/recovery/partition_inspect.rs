// SPDX-License-Identifier: MIT
//! Checked, read-only GPT reports. Never construct an Edit or an apply plan.
use super::*;

pub(crate) struct Backup {
    disk: Disk,
    table: Gpt,
}

fn invalid() -> io::Error {
    io::Error::other("use ukerec help partition; only previews are supported")
}

fn checked(d: &Disk, exclusive: bool) -> Result<(File, Gpt)> {
    let file = d.open(exclusive, false)?;
    let table = Gpt::read(&file, d)?;
    if exclusive {
        d.kernel_map(&table)?;
    }
    Ok((file, table))
}

fn scan() -> Result<String> {
    let inventory = list()?;
    let mut rows = vec![];
    for line in inventory.lines().take(16) {
        let Some(node) = line
            .split_ascii_whitespace()
            .next()
            .filter(|n| disk_name(n).is_ok())
        else {
            continue;
        };
        let inspect = || -> Result<String> {
            let d = Disk::identify(node)?;
            let (_file, g) = checked(&d, false)?;
            g.report(&d, "verify", d.kind()?)
        };
        rows.push(
            inspect()
                .unwrap_or_else(|e| format!("{node} unverified: {e}"))
                .trim_end()
                .to_string(),
        );
    }
    if rows.is_empty() {
        return Ok(inventory);
    }
    Ok(rows.join("\n"))
}

fn layout(d: &Disk, g: &Gpt, mode: &str) -> Result<String> {
    use std::fmt::Write;
    let parts = g.parts(d)?;
    let mut rows = vec![format!(
        "{} sector_bytes={} usable_lba={}..{} partitions={}",
        d.node,
        d.sector,
        g.first(),
        g.last(),
        parts.len()
    )];
    if mode == "visualize" {
        let mut bar = String::new();
        let count = g.last() - g.first() + 1;
        // '_' free, '#' occupied and '+' a cell spanning multiple partitions.
        for i in 0..64 {
            let first = g.first() + count * i / 64;
            let last = g.first() + count * (i + 1) / 64;
            let n = parts
                .iter()
                .filter(|p| p.first < last && first <= p.last)
                .count();
            bar.push(match n {
                0 => '_',
                1 => '#',
                _ => '+',
            });
        }
        rows.push(format!("[{bar}]  _ free  # occupied  + multiple"));
    }
    for p in parts {
        let mut row = format!(
            "#{} LBA {}..{} bytes={}",
            p.index,
            p.first,
            p.last,
            (p.last - p.first + 1) * d.sector
        );
        if mode == "align-check" {
            let unit = MIB / d.sector;
            let _ = write!(
                row,
                " start_1MiB={} end_boundary_1MiB={}",
                p.first % unit == 0,
                (p.last + 1) % unit == 0
            );
        }
        rows.push(row);
    }
    Ok(rows.join("\n"))
}

fn difference(d: &Disk, g: &Gpt, saved: &Backup) -> Result<String> {
    let old = &saved.table;
    check(
        saved.disk == *d
            && old.primary[56..72] == g.primary[56..72]
            && old.count() == g.count()
            && old.first() == g.first()
            && old.last() == g.last(),
        "Disk, attachment or GPT geometry differs from the RAM snapshot",
    )?;
    old.parts(d)?;
    if old == g {
        return Ok("GPT unchanged".into());
    }
    let mut changes = vec![];
    for (i, (a, b)) in old
        .entries
        .chunks_exact(128)
        .zip(g.entries.chunks_exact(128))
        .take(g.count())
        .enumerate()
    {
        if a != b {
            let action = if a == [0; 128] {
                "added"
            } else if b == [0; 128] {
                "removed"
            } else {
                "changed"
            };
            changes.push(format!("#{} {action}", i + 1));
        }
    }
    if changes.is_empty() {
        changes.push("header, padding or MBR differs".into());
    }
    Ok(format!("Changes since backup: {}", changes.join(", ")))
}

fn preview(d: &Disk, g: &Gpt, action: &str, n: &str, value: &str) -> Result<String> {
    check(d.usb, "Only removable USB data partitions can be previewed")?;
    let index = number(n)?;
    let parts = g.parts(d)?;
    let part = parts
        .iter()
        .find(|p| p.index as u64 == index)
        .ok_or_else(invalid)?;
    let start = (part.index - 1) * 128;
    let entry = &g.entries[start..start + 128];
    check(
        entry[..16] == LINUX_DATA && wide(entry, 48) == 0,
        "Select an unprotected Linux data partition",
    )?;
    let bytes = (part.last - part.first + 1) * d.sector;
    let details=match action{
        "resize"=>{
            let unit=MIB/d.sector;
            let mib=number(value)?;
            check(mib>0&&mib<=d.bytes/MIB&&part.first%unit==0,"Expected an aligned partition and a valid size in MiB")?;
            let end=part.first + mib*unit - 1;
            check(end>=part.last,"Shrinking is unsupported")?;
            check(end<=g.last()&&parts.iter().all(|p|p.first<=part.first||p.first>end),"Expansion would overlap a partition or GPT metadata")?;
            format!("current_bytes={bytes} proposed_bytes={} LBA {}..{end}. Filesystem growth is separate.",mib*MIB,part.first)
        }
        "format" if matches!(value,"ext4"|"btrfs")=>format!("{value} on {bytes} bytes would destroy all data on this partition. Filesystem feasibility unverified."),
        _=>return Err(invalid()),
    };
    Ok(format!(
        "Dry run only. {} #{index} {details} No changes.",
        d.node
    ))
}

pub(crate) fn run(args: &[&str], saved: &mut Option<Backup>) -> Result<String> {
    let _session = SESSION.try_lock().map_err(|_| io::ErrorKind::WouldBlock)?;
    let (action, node, edit) = match args {
        ["partition", "scan"] => return scan(),
        ["partition", a @ ("align-check" | "scan" | "visualize" | "export" | "backup-gpt" | "compare"), node] => {
            (*a, *node, None)
        }
        ["partition", a @ ("restore-gpt" | "import"), node, "--dry-run"]
        | ["partition", a @ ("restore-gpt" | "import"), "--dry-run", node] => (*a, *node, None),
        ["partition", a @ ("resize" | "format"), node, n, value, "--dry-run"]
        | ["partition", a @ ("resize" | "format"), "--dry-run", node, n, value] => {
            (*a, *node, Some((*n, *value)))
        }
        _ => return Err(invalid()),
    };
    let d = Disk::identify(node)?;
    let (_file, g) = checked(&d, edit.is_some())?;
    if let Some((n, value)) = edit {
        return preview(&d, &g, action, n, value);
    }
    match action {
        "scan" => g.report(&d, "verify", d.kind()?),
        "backup-gpt" => {
            let summary = layout(&d, &g, "export")?;
            *saved = Some(Backup { disk: d, table: g });
            Ok(format!("One checked GPT snapshot in session RAM; text below is a redacted report only.\n{summary}"))
        }
        "compare" | "restore-gpt" | "import" => {
            let backup = saved
                .as_ref()
                .ok_or_else(|| io::Error::other("Run partition backup-gpt on this disk first"))?;
            let diff = difference(&d, &g, backup)?;
            if action == "compare" {
                return Ok(diff);
            }
            Ok(format!("Dry run only. {diff}. RAM snapshot layout follows. No writes or data recovery.\n{}",layout(&d,&backup.table,"export")?))
        }
        _ => layout(&d, &g, action),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn snapshot_is_attachment_bound_and_redacted() {
        for s in [512, 4096] {
            let (file, disk, mut g) = super::super::tests::image(s);
            g.create(&disk, 1, 4).unwrap();
            super::super::tests::save(&file, &disk, &g);
            let saved = Backup {
                disk: disk.clone(),
                table: Gpt::read(&file, &disk).unwrap(),
            };
            assert_eq!(difference(&disk, &g, &saved).unwrap(), "GPT unchanged");
            assert!(layout(&disk, &g, "align-check")
                .unwrap()
                .contains("start_1MiB=true"));
            assert!(layout(&disk, &g, "visualize").unwrap().contains('#'));
            assert!(!layout(&disk, &g, "export").unwrap().contains("UkeData"));
            g.create(&disk, 8, 2).unwrap();
            assert!(difference(&disk, &g, &saved).unwrap().contains("#2 added"));
            let mut other = disk.clone();
            other.seq += 1;
            assert!(difference(&other, &g, &saved).is_err());
            g.primary[56] ^= 1;
            assert!(difference(&disk, &g, &saved).is_err());
            assert_eq!(Gpt::read(&file, &disk).unwrap(), saved.table);
        }
    }
    #[test]
    fn only_safe_preview_geometry() {
        let (_, mut d, mut g) = super::super::tests::image(4096);
        g.create(&d, 1, 4).unwrap();
        g.create(&d, 10, 4).unwrap();
        assert!(preview(&d, &g, "resize", "1", "9").is_ok());
        for bad in ["0", "2", "10", "31", "18446744073709551615"] {
            assert!(preview(&d, &g, "resize", "1", bad).is_err());
        }
        assert!(preview(&d, &g, "format", "1", "ext4")
            .unwrap()
            .contains("destroy"));
        assert!(preview(&d, &g, "format", "1", "arbitrary").is_err());
        g.entries[48] = 1;
        assert!(preview(&d, &g, "format", "1", "ext4").is_err());
        g.entries[48] = 0;
        d.usb = false;
        assert!(preview(&d, &g, "resize", "1", "8").is_err());
    }
    #[test]
    fn no_apply_or_external_input() {
        for command in [
            "partition restore-gpt /dev/sda CONFIRM",
            "partition import /tmp/foreign --dry-run",
            "partition resize /dev/sda 1 5 CONFIRM",
            "partition format /dev/sda 1 ext4 CONFIRM",
        ] {
            assert!(run(
                &command.split_ascii_whitespace().collect::<Vec<_>>(),
                &mut None
            )
            .is_err());
        }
    }
}

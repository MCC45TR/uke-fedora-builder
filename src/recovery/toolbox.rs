// SPDX-License-Identifier: MIT
//! The UI transports typed actions. Rust owns the accepted syntax and consent.
use crate::{partition, probes, rescue, Backend};
use std::{
    io, thread,
    time::{Duration, Instant},
};
pub const HELP: &str =
    "ukerec doctor [--deep] | boot status|list|reason|verify|panic|timeline|history|rollback
ukerec disk list|health|errors | kernel config|compare | modules failed | drivers missing
ukerec firmware missing | dt info | pstore | dmesg [-T] [--level err,warn] | dmesg -w|--follow [COUNT]
ukerec cpu cores|frequencies|governor | gpu status|frequencies | ram status | ufs health|gear
ukerec battery health|cycles|temperature | charging protocol | display panel|refresh-rate | touch firmware
ukerec audio status | bluetooth status | dsp status | wifi firmware|signal|diagnostics | network test
ukerec regulators list | clocks list | thermal zones
ukerec inspect top|htop|ps aux|pstree|pgrep NAME|pidof NAME|lsof [-p PID]|fuser /dev/NAME|free -h
ukerec inspect vmstat|iostat|mpstat|pidstat|lsmod|modinfo NAME|lscpu|lsusb -t|lspci|lsinput|evtest|sensors|rfkill
ukerec inspect ip addr|route|neigh | inspect ss|netstat | inspect lsblk -f|blkid|findmnt|fdisk -l
ukerec inspect parted [DISK] print | inspect blockdev --getsize64 DISK
ukerec test touch|buttons|display|sensors|rotation|pen|keyboard|usb|charging|all
ukerec report export|diff | capabilities | status --json | help GROUP
ukerec files find ROOT QUERY | hash PATH | pull HOME LOCAL | push LOCAL HOME (PC)
ukerec backup verify [ID] | generations | estimate | resume --stdin
ukerec backup browse ID --stdin | diff ID ID --stdin
ukerec backup restore-file ID PATH NEW_PATH CONFIRM --stdin
ukerec watch thermal|power|jobs [COUNT] | wait files|network|firmware|tools [COUNT] | cancel files
COUNT is 1..12 at one-second intervals. Use wait tools for scans.";
#[derive(Default)]
pub struct State {
    scan: Option<thread::JoinHandle<io::Result<String>>>,
    pub(crate) gpt: Option<partition::inspection::Backup>,
    result: Option<String>,
    pending: Option<(String, Instant)>,
}
fn denied() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}
fn clean(s: String) -> String {
    let s: String = s
        .chars()
        .filter(|c| !c.is_control() || matches!(c, '\n' | '\t'))
        .collect();
    if s.len() > 32000 {
        format!("{}\n[truncated]", &s[..s.floor_char_boundary(31900)])
    } else if s.is_empty() {
        "no observations".into()
    } else {
        s
    }
}
impl State {
    fn poll(&mut self) -> io::Result<String> {
        if let Some(job) = &self.scan {
            if !job.is_finished() {
                return Ok("running".into());
            }
            let j = self.scan.take().unwrap();
            let result = j.join().map_err(|_| io::Error::other("scan stopped"))?;
            self.result = Some(result.unwrap_or_else(|e| format!("failed: {e}")));
        }
        Ok(self.result.clone().unwrap_or_else(|| "idle".into()))
    }
    fn launch(&mut self, slot: i32, args: &[&str]) -> io::Result<String> {
        if self.poll()? == "running" {
            return Err(io::ErrorKind::WouldBlock.into());
        }
        let cmd = args.join("\t");
        self.scan = Some(
            thread::Builder::new()
                .name("uke-inspect".into())
                .spawn(move || probes::run(slot, &cmd.split('\t').collect::<Vec<_>>()))?,
        );
        self.result = None;
        Ok("queued; use ukerec wait tools".into())
    }
    fn consume(&mut self, cmd: &str) -> bool {
        self.pending
            .take()
            .is_some_and(|(s, at)| s == cmd && at.elapsed() < Duration::from_secs(45))
    }
}
// b.sharing also covers the authenticated network broker. A live broker
// owns no media when started without a USB disk. The exclusive kernel open
// is still mandatory, including for mounts in another namespace.
fn can_partition(b: &Backend) -> bool {
    !b.guest_active
        && !b.users.is_empty()
        && !b.file_usb
        && !b.media_requested
        && (!b.sharing
            || (b.network_active && b.network_owner.is_some() && b.network_files.is_some()))
}
fn review(a: &[&str]) -> bool {
    let disk = |d: &str| {
        d.strip_prefix("/dev/sd").is_some_and(|v| {
            !v.is_empty() && v.len() <= 3 && v.bytes().all(|b| b.is_ascii_lowercase())
        })
    };
    let number = |n: &str| {
        n.len() <= 10
            && n.bytes().all(|b| b.is_ascii_digit())
            && n.parse::<u32>().is_ok_and(|v| v > 0)
    };
    match a {
        ["partition", "create", d, x, y, "CONFIRM"] => disk(d) && number(x) && number(y),
        ["partition", "delete", d, n, "CONFIRM"] => disk(d) && number(n),
        ["repair", _, "CONFIRM"] => rescue::op(a, true).is_ok(),
        ["boot", "rollback", "CONFIRM"] => true,
        _ => false,
    }
}
pub fn command(b: &mut Backend, line: &str, confirmed: bool) -> String {
    match dispatch(b, line, confirmed) {
        Ok(s) => clean(s),
        Err(e) => format!("error: {e}"),
    }
}
fn dispatch(b: &mut Backend, line: &str, confirmed: bool) -> io::Result<String> {
    if std::process::id() != 1
        || !crate::repair::local_allowed()
        || b.layout_frozen
        || b.detached.is_some()
        || b.provision_media
        || b.session.is_some()
        || b.fs_job.is_some()
        || (!b.network_active && crate::usb::owner(b).is_none())
    {
        return Err(denied());
    }
    let a = line.split('\t').collect::<Vec<_>>();
    let a = a.as_slice();
    if confirmed && (!review(a) || !b.control.tools.consume(line)) {
        return Err(denied());
    }
    if review(a) {
        if b.guest_active || b.users.is_empty() || !b.touched || crate::battery() < 40 {
            return Err(denied());
        }
        if a[0] == "repair" && (!b.network_active || b.network_files.is_none()) {
            return Err(io::Error::other("use files on first"));
        }
        if a[0] == "boot" {
            rollback_target(b)?;
        }
        if !confirmed {
            let prompt = match a[0] {
                "partition" if can_partition(b) => partition::review(a)?,
                "repair" => format!("Fedora / {} repair. System files may change.", a[1]),
                "boot" => format!(
                    "Switch to verified slot {} and restart",
                    rollback_target(b)?
                ),
                _ => return Err(denied()),
            };
            b.control.tools.pending = Some((line.into(), Instant::now()));
            return Ok(format!("@confirm {prompt}"));
        }
    }
    match a {
        ["job", "tools"] => b.control.tools.poll(),
        ["boot", "rollback"] | ["boot", "rollback", "--dry-run" | "CONFIRM"] => {
            let target = rollback_target(b)?;
            if confirmed {
                crate::restart::commit(b, target);
                return Err(io::Error::other("restart did not complete"));
            }
            Ok(format!(
                "verified fallback {target}; use boot rollback CONFIRM and review on tablet"
            ))
        }
        ["boot", "verify" | "list"] | ["doctor", "--deep"] | ["kernel", "compare"] => {
            b.control.tools.launch(b.slot, a)
        }
        ["capabilities"] => {
            let available = |s| std::path::Path::new(s).is_file();
            Ok(format!(
                "{}\nFedora account={} files={} USB serial={} slot selector={} kernel config={} pstore={}\nUFS: use local planner. USB GPT writes require local review.\n{}",
                probes::status(b.slot), !b.users.is_empty(), b.network_files.is_some(),
                crate::usb::owner(b).is_some(), available("/bin/uke-recovery-boot"),
                available("/proc/config.gz"), std::path::Path::new("/sys/fs/pstore").is_dir(), HELP
            ))
        }
        ["disk", "gpt", "verify"] => {
            let report = partition::run(&["partition", "list"], false)?;
            let mut rows = Vec::new();
            for disk in report
                .lines()
                .filter_map(|s| s.split_whitespace().next())
                .filter(|d| d.starts_with("/dev/"))
                .take(16)
            {
                let result = partition::run(&["partition", "verify", disk], false)
                    .unwrap_or_else(|e| format!("{disk} unverified: {e}"));
                rows.push(result);
            }
            Ok(if rows.is_empty() {
                report
            } else {
                rows.join("\n")
            })
        }
        ["disk", "list"] => partition::run(&["partition", "list"], false),
        ["partition", "backup-gpt" | "compare" | "restore-gpt" | "import" | "resize" | "format"
        | "align-check" | "scan" | "visualize" | "export", ..] => {
            if b.guest_active || b.users.is_empty() || confirmed {
                return Err(denied());
            }
            if a == ["partition", "scan"] {
                return b.control.tools.launch(b.slot, a);
            }
            partition::inspection::run(a, &mut b.control.tools.gpt)
        }
        ["partition", ..] | ["disk", "gpt", ..] => {
            if matches!(a, ["partition", "create" | "delete", ..]) && !can_partition(b) {
                return Err(denied());
            }
            partition::run(a, confirmed)
        }
        ["luks", ..] => rescue::run(b, a, confirmed),
        ["journal" | "systemctl" | "dnf" | "rpm" | "repair", ..]
        | ["disk", "usage" | "check" | "cleanup", ..] => {
            if b.guest_active || b.network_files.is_none() {
                return Err(io::Error::other("use files on first"));
            }
            Ok(format!("@worker {}", rescue::op(a, confirmed)?))
        }
        ["dmesg", ..] | ["pstore"] | ["boot", "panic"] if b.guest_active || b.users.is_empty() => {
            Err(denied())
        }
        ["inspect", args @ ..] if !probes::valid_inspection(args) => {
            Err(io::ErrorKind::InvalidInput.into())
        }
        ["inspect", "evtest"] if b.guest_active || b.users.is_empty() => Err(denied()),
        ["inspect", "ps" | "pidof" | "pgrep" | "top" | "htop" | "pidstat" | "pstree" | "lsof" | "fuser"
        | "lsblk" | "blkid" | "fdisk" | "parted" | "lsusb", ..]
        | ["regulators" | "clocks", "list"]
        | ["thermal", "zones"]
        | ["battery", "health" | "cycles" | "temperature"]
        | ["charging", "protocol"]
        | ["ufs", "health" | "gear"]
        | ["touch", "firmware"] => b.control.tools.launch(b.slot, a),
        _ => probes::run(b.slot, a),
    }
}
fn rollback_target(b: &Backend) -> io::Result<&'static str> {
    let t = match b.slot {
        1 => "B",
        2 => "A",
        _ => return Err(denied()),
    };
    let result = crate::restart::check(b, t);
    if !result.starts_with("ready: ") {
        return Err(io::Error::other(
            result.trim_start_matches("error: ").to_owned(),
        ));
    }
    Ok(t)
}
#[test]
fn local_single_use() {
    let mut t = State::default();
    let c = "partition\tcreate\t/dev/sdz\t1\t16\tCONFIRM";
    assert!(review(&c.split('\t').collect::<Vec<_>>()));
    assert!(!review(&[
        "partition",
        "delete",
        "/dev/sda/../b",
        "1",
        "CONFIRM"
    ]));
    assert!(!review(&["repair", "other", "CONFIRM"]));
    t.pending = Some((c.into(), Instant::now()));
    assert!(!t.consume("other"));
    assert!(!t.consume(c));
    t.pending = Some((c.into(), Instant::now() - Duration::from_secs(46)));
    assert!(!t.consume(c));
    t.pending = Some((c.into(), Instant::now()));
    assert!(t.consume(c));
    assert!(!t.consume(c));
    assert!(dispatch(&mut Backend::default(), c, true).is_err())
}

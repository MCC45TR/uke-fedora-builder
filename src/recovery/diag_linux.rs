// SPDX-License-Identifier: MIT
pub(super) fn supports(cmd: &str, args: &[&str]) -> bool {
    match cmd {
        "ps" => args == ["aux"],
        "free" => args == ["-h"],
        "ip" => matches!(args, ["addr" | "address" | "route" | "neigh"]),
        "lsblk" => args == ["-f"],
        "lsusb" => args.is_empty() || args == ["-t"],
        "top" => matches!(args, [] | ["-b", "-n", "1"]),
        "pgrep" | "pidof" | "modinfo" => {
            matches!(args,[name] if word(name)&&!name.starts_with('-'))
        }
        "lsof" => {
            args.is_empty() || matches!(args,["-p",p] if p.parse::<u32>().is_ok_and(|pid|pid>0))
        }
        "rfkill" => matches!(args, [] | ["list"]),
        "ss" | "netstat" => matches!(args, [] | ["-an" | "-na" | "-tuna"]),
        "htop" | "pstree" | "pidstat" | "iostat" | "mpstat" | "lscpu" | "lspci" | "lsinput"
        | "evtest" | "findmnt" => args.is_empty(),
        "fuser" | "blkid" | "fdisk" | "parted" | "blockdev" => match (cmd, args) {
            ("blkid", []) | ("fdisk", ["-l"]) | ("parted", ["print"]) => true,
            ("fuser" | "blkid", [dev])
            | ("fdisk", ["-l", dev])
            | ("parted", [dev, "print"])
            | ("blockdev", ["--getsize64", dev]) => dev.strip_prefix("/dev/").is_some_and(word),
            _ => false,
        },
        _ => false,
    }
}

use super::{diagnostic, input_summary, paths, read};
use std::{
    fs,
    io::{self, Read},
    path::Path,
};
#[path = "diag_disk.rs"]
mod disk;
#[path = "diag_hardware.rs"]
mod hardware;
pub(super) fn probe(args: &[&str]) -> io::Result<String> {
    hardware::probe(args)
}

fn invalid() -> io::Error {
    io::Error::other("unsupported read-only query; see ukerec help inspect")
}
fn word(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s != "."
        && s != ".."
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".:+_-".contains(&b))
}
fn bounded(p: impl AsRef<Path>) -> String {
    let mut v = Vec::new();
    if fs::File::open(p)
        .and_then(|f| f.take(128 * 1024).read_to_end(&mut v))
        .is_err()
    {
        return String::new();
    }
    String::from_utf8_lossy(&v).trim_end().to_owned()
}
fn observed(rows: Vec<String>) -> String {
    if rows.is_empty() {
        "no observations available".into()
    } else {
        rows.join("\n")
    }
}
struct Task {
    pid: u32,
    ppid: u32,
    comm: String,
    state: char,
    ticks: u64,
    rss: u64,
    threads: u64,
    cpu: f64,
}
fn parse_task(stat: &str, status: &str, uptime: f64, hz: f64) -> Option<Task> {
    // comm can contain spaces and closing parentheses. Never read cmdline or environ.
    let (pid, rest) = stat.split_once(" (")?;
    let (comm, rest) = rest.rsplit_once(") ")?;
    let f: Vec<_> = rest.split_ascii_whitespace().collect();
    let num = |idx: usize| f.get(idx)?.parse::<u64>().ok();
    let ticks = num(11)?.checked_add(num(12)?)?;
    let seconds = uptime - num(19)? as f64 / hz;
    let rss = status
        .lines()
        .find_map(|s| {
            s.strip_prefix("VmRSS:")?
                .split_whitespace()
                .next()?
                .parse()
                .ok()
        })
        .unwrap_or(0);
    Some(Task {
        pid: pid.parse().ok()?,
        ppid: f.get(1)?.parse().ok()?,
        comm: if word(comm) {
            comm.into()
        } else {
            "[other]".into()
        },
        state: f
            .first()?
            .chars()
            .next()
            .filter(char::is_ascii_alphabetic)?,
        ticks,
        rss,
        threads: num(17)?,
        cpu: if seconds > 0. {
            ticks as f64 * 100. / (seconds * hz)
        } else {
            0.
        },
    })
}
fn tasks() -> Vec<Task> {
    unsafe extern "C" {
        fn sysconf(n: i32) -> std::ffi::c_long;
    }
    // Linux _SC_CLK_TCK, evaluated against the running target.
    let hz = unsafe { sysconf(2) }.max(1) as f64;
    let uptime = read("/proc/uptime")
        .split_whitespace()
        .next()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0.);
    let mut out = Vec::new();
    for p in paths("/proc") {
        if p.file_name()
            .is_none_or(|n| !n.as_encoded_bytes().iter().all(u8::is_ascii_digit))
        {
            continue;
        }
        if let Some(t) = parse_task(&read(p.join("stat")), &read(p.join("status")), uptime, hz) {
            out.push(t)
        }
    }
    out.sort_by_key(|p| p.pid);
    out
}
fn fd_kind(path: &Path) -> &'static str {
    let raw = path.as_os_str().as_encoded_bytes();
    if raw.starts_with(b"socket:") {
        "socket"
    } else if raw.starts_with(b"pipe:") {
        "pipe"
    } else if raw.starts_with(b"anon_inode:") {
        "anon"
    } else if path.starts_with("/dev") {
        "device"
    } else {
        "file"
    }
}
fn open_files(tasks: &[Task], args: &[&str]) -> io::Result<String> {
    let (pid, target) = match args {
        ["lsof"] => (None, None),
        ["lsof", "-p", p] => (Some(p.parse::<u32>().map_err(|_| invalid())?), None),
        ["fuser", p] if p.strip_prefix("/dev/").is_some_and(word) => (None, Some(Path::new(p))),
        _ => return Err(invalid()),
    };
    let mut rows = vec!["PID COMM FD TYPE".to_string()];
    let mut budget = 4096;
    for t in tasks.iter().filter(|t| pid.is_none_or(|p| p == t.pid)) {
        for fd in paths(&format!("/proc/{}/fd", t.pid)) {
            if budget == 0 || rows.len() > 480 {
                rows.push("sample limit reached".into());
                return Ok(observed(rows));
            }
            budget -= 1;
            let Ok(path) = fs::read_link(&fd) else {
                continue;
            };
            if target.is_some_and(|v| v != path) {
                continue;
            }
            let Some(number) = fd
                .file_name()
                .and_then(|v| v.to_str())
                .and_then(|v| v.parse::<u32>().ok())
            else {
                continue;
            };
            rows.push(format!("{} {} {number} {}", t.pid, t.comm, fd_kind(&path)));
        }
    }
    Ok(observed(rows))
}
fn process(args: &[&str]) -> io::Result<String> {
    let mut t = tasks();
    let mut rows = Vec::new();
    match args {
        ["pgrep" | "pidof", name] if word(name) => {
            rows.extend(
                t.iter()
                    .filter(|p| {
                        if args[0] == "pidof" {
                            p.comm == *name
                        } else {
                            p.comm.contains(name)
                        }
                    })
                    .map(|p| p.pid.to_string()),
            );
            if args[0] == "pidof" && !rows.is_empty() {
                return Ok(rows.join(" "));
            }
        }
        ["pstree"] => {
            let by_pid: std::collections::BTreeMap<_, _> = t.iter().map(|p| (p.pid, p)).collect();
            let mut children = std::collections::BTreeMap::new();
            for p in &t {
                let root = if by_pid.contains_key(&p.ppid) {
                    p.ppid
                } else {
                    0
                };
                children.entry(root).or_insert_with(Vec::new).push(p);
            }
            let mut stack = vec![(0u32, 0usize)];
            while let Some((id, depth)) = stack.pop() {
                if let Some(p) = by_pid.get(&id) {
                    rows.push(format!(
                        "{}{}({id})",
                        "  ".repeat(depth.saturating_sub(1).min(20)),
                        p.comm
                    ));
                }
                if let Some(v) = children.remove(&id) {
                    stack.extend(v.iter().rev().map(|p| (p.pid, depth + 1)));
                }
            }
        }
        ["lsof" | "fuser", ..] => return open_files(&t, args),
        ["top" | "htop" | "pidstat"] | ["ps", "aux"] | ["top", "-b", "-n", "1"] => {
            if args[0] == "top" || args[0] == "htop" {
                rows.push(format!(
                    "{} sampled tasks, load {}",
                    t.len(),
                    read("/proc/loadavg")
                ));
                if args[0] == "htop" {
                    rows.push(memory());
                }
                t.sort_by(|a, b| b.cpu.total_cmp(&a.cpu));
                t.truncate(40);
            }
            rows.push("PID PPID S THREADS CPU%_LIFE TICKS RSS_KiB COMM".into());
            for p in t {
                rows.push(format!(
                    "{} {} {} {} {:.1} {} {} {}",
                    p.pid, p.ppid, p.state, p.threads, p.cpu, p.ticks, p.rss, p.comm
                ))
            }
        }
        _ => return Err(invalid()),
    }
    Ok(observed(rows))
}
fn memory() -> String {
    let info = read("/proc/meminfo");
    let mut rows = Vec::new();
    for row in info.lines() {
        let mut f = row.split_whitespace();
        let Some(
            label @ ("MemTotal:" | "MemFree:" | "MemAvailable:" | "Cached:" | "Buffers:"
            | "SwapTotal:" | "SwapFree:"),
        ) = f.next()
        else {
            continue;
        };
        if let Some(kib) = f.next().and_then(|s| s.parse::<u64>().ok()) {
            rows.push(if kib >= 1048576 {
                format!("{label} {:.2} GiB", kib as f64 / 1048576.)
            } else {
                format!("{label} {:.1} MiB", kib as f64 / 1024.)
            });
        }
    }
    observed(rows)
}
fn utilization(cmd: &str) -> String {
    let mut rows = Vec::new();
    if cmd == "mpstat" {
        rows.push("CPU user% nice% system% idle% iowait% irq% softirq% steal% (since boot)".into());
        for s in bounded("/proc/stat")
            .lines()
            .filter(|s| s.starts_with("cpu"))
            .take(128)
        {
            let mut f = s.split_whitespace();
            let name = f.next().unwrap_or("cpu");
            let values: Vec<_> = f
                .take(8)
                .filter_map(|n| n.parse::<u64>().ok())
                .map(|v| v as f64)
                .collect();
            let total = values.iter().sum::<f64>();
            if values.len() == 8 && total > 0. {
                rows.push(format!(
                    "{name} {}",
                    values
                        .iter()
                        .map(|v| format!("{:.1}", 100. * v / total))
                        .collect::<Vec<_>>()
                        .join(" ")
                ))
            }
        }
    } else {
        rows.push("DEVICE reads read_KiB writes written_KiB inflight busy_ms (since boot)".into());
        for s in bounded("/proc/diskstats").lines() {
            let f: Vec<_> = s.split_whitespace().collect();
            if f.len() < 14 || !word(f[2]) {
                continue;
            }
            let (Ok(r), Ok(w)) = (f[5].parse::<u64>(), f[9].parse::<u64>()) else {
                continue;
            };
            rows.push(format!(
                "{} {} {} {} {} {} {}",
                f[2],
                f[3],
                r / 2,
                f[7],
                w / 2,
                f[11],
                f[12]
            ));
        }
    }
    observed(rows)
}
fn network(cmd: &str) -> String {
    let mut rows = Vec::new();
    match cmd {
        "addr" | "address" => {
            rows.push(diagnostic("ip"));
            let fib = bounded("/proc/net/fib_trie");
            let mut prev = "";
            let mut ips = std::collections::BTreeSet::new();
            for s in fib.lines() {
                if s.contains("/32 host LOCAL") {
                    if let Ok(ip) = prev.parse::<std::net::Ipv4Addr>() {
                        ips.insert(ip);
                    }
                }
                prev = s.split_whitespace().last().unwrap_or("");
            }
            rows.extend(ips.iter().map(|ip| format!("local IPv4={ip}")));
        }
        "route" | "test" => {
            if cmd == "test" {
                rows.push(
                    "Passive link and IPv4 route check. Internet reachability untested.".into(),
                );
                rows.push(diagnostic("ip"));
            }
            let mut default = false;
            for s in bounded("/proc/net/route").lines().skip(1) {
                let v: Vec<_> = s.split_whitespace().collect();
                if v.len() < 8 || !word(v[0]) {
                    continue;
                }
                let addr = |i: usize| {
                    u32::from_str_radix(v[i], 16)
                        .ok()
                        .map(|n| std::net::Ipv4Addr::from(n.to_le_bytes()))
                };
                if let (Some(dst), Some(mask), Some(via)) = (addr(1), addr(7), addr(2)) {
                    default |= dst.is_unspecified() && mask.is_unspecified();
                    rows.push(format!(
                        "{} dest={dst} mask={mask} via={via} metric={}",
                        v[0], v[6]
                    ));
                }
            }
            if cmd == "test" {
                rows.push(format!("default_route_present={default}"))
            }
        }
        "neigh" => {
            for s in bounded("/proc/net/arp").lines().skip(1) {
                let v: Vec<_> = s.split_whitespace().collect();
                if v.len() == 6 && word(v[5]) && word(v[2]) {
                    rows.push(format!("{} IPv4 ARP flags={}", v[5], v[2]));
                }
            }
        }
        _ => {
            rows.push("PROTO LOCAL_PORT STATE (hex)".into());
            for t in ["tcp", "tcp6", "udp", "udp6"] {
                for s in bounded(format!("/proc/net/{t}")).lines().skip(1) {
                    let v: Vec<_> = s.split_whitespace().collect();
                    if v.len() < 4 || !word(v[3]) {
                        continue;
                    }
                    if let Some(port) = v[1]
                        .rsplit_once(':')
                        .and_then(|(_, p)| u16::from_str_radix(p, 16).ok())
                    {
                        rows.push(format!("{t} {port} {}", v[3]));
                    }
                }
            }
        }
    }
    observed(rows)
}
pub(super) fn inspect(a: &[&str]) -> io::Result<String> {
    let (&cmd, args) = a.split_first().ok_or_else(invalid)?;
    if matches!(
        a,
        ["lsmod" | "vmstat" | "sensors" | "ps" | "free" | "ip" | "lsblk"]
    ) {
        return Ok(diagnostic(cmd));
    }
    if !supports(cmd, args) {
        return Err(invalid());
    }
    Ok(match a {
        ["free", "-h"] => memory(),
        ["iostat" | "mpstat"] => utilization(cmd),
        ["ip", sub] => network(sub),
        ["ss" | "netstat"] | ["ss" | "netstat", "-an" | "-na" | "-tuna"] => network(cmd),
        ["evtest"] => ["touch", "buttons", "pen", "keyboard"]
            .map(input_summary)
            .join("\n"),
        ["lsblk" | "fdisk" | "parted" | "findmnt" | "blkid" | "blockdev", ..] => disk::inspect(a)?,
        ["lscpu" | "lsusb" | "modinfo" | "rfkill" | "lspci" | "lsinput", ..] => {
            hardware::inspect(a)?
        }
        _ => process(a)?,
    })
}

#[test]
fn proc_stat_indices_and_redaction() {
    let sample = parse_task(
        "7 (demo process) S 1 0 0 0 0 0 0 0 0 0 100 50 0 0 20 0 2 0 250 0 0",
        "VmRSS: 42 kB",
        5.,
        100.,
    )
    .unwrap();
    assert_eq!(
        (
            sample.pid,
            sample.ppid,
            sample.ticks,
            sample.rss,
            sample.threads
        ),
        (7, 1, 150, 42, 2)
    );
    assert_eq!(sample.cpu, 60.);
    assert_eq!(sample.comm, "[other]");
    assert!(parse_task("1 (broken) R 1", "", 1., 100.).is_none());
    assert_eq!(fd_kind(Path::new("/home/user/file")), "file");
    assert_eq!(fd_kind(Path::new("socket:[123]")), "socket");
}
#[test]
fn host_counter_snapshots() {
    assert!(inspect(&["free", "-h"]).unwrap().contains("MemTotal:"));
    assert!(inspect(&["mpstat"]).unwrap().contains("\ncpu "));
    assert!(inspect(&["ps", "aux"]).unwrap().contains("CPU%_LIFE"));
    assert!(inspect(&["lscpu"]).unwrap().contains("architecture="));
    assert!(inspect(&["findmnt"])
        .unwrap()
        .lines()
        .all(|s| !s.contains("/home/")));
    let net = inspect(&["ip", "neigh"]).unwrap();
    assert!(net.lines().all(|s| !s.contains(':')));
}
#[test]
fn no_inspection_mutations() {
    for a in [
        "rfkill block",
        "ip link down",
        "ip route add",
        "fuser -k /dev/sda",
        "lsof /etc/shadow",
        "modinfo ../x",
        "parted /dev/sda mklabel",
        "fdisk /dev/sda",
        "blockdev --setrw /dev/sda",
        "pgrep -a",
        "ss -K",
        "evtest --grab",
        "lsusb -v",
    ] {
        let args: Vec<_> = a.split_whitespace().collect();
        assert!(!super::valid_inspection(&args), "{a}");
        assert!(inspect(&args).is_err(), "{a}");
    }
    for a in [
        "top",
        "htop",
        "ps aux",
        "pstree",
        "pgrep init",
        "pidof init",
        "lsof -p 1",
        "fuser /dev/ttyGS0",
        "free -h",
        "vmstat",
        "iostat",
        "mpstat",
        "pidstat",
        "lsmod",
        "modinfo msm",
        "lscpu",
        "lsusb -t",
        "lspci",
        "lsinput",
        "evtest",
        "sensors",
        "rfkill",
        "ip route",
        "ip addr",
        "ip neigh",
        "ss",
        "netstat",
        "lsblk -f",
        "blkid",
        "findmnt",
        "fdisk -l",
        "parted print",
        "parted /dev/sda print",
        "blockdev --getsize64 /dev/sda",
    ] {
        assert!(
            super::valid_inspection(&a.split_whitespace().collect::<Vec<_>>()),
            "{a}"
        );
    }
}

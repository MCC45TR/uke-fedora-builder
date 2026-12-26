// SPDX-License-Identifier: MIT
// The chrooted console can request only these reports from PID 1.
// No user-selected path, command, SSID, address, key or calibration data.
use std::{fs, io, os::unix::net::UnixDatagram, path::Path};
const COMMANDS: [&str; 35] = [
    "diag",
    "wifi",
    "power",
    "cpu",
    "usb",
    "log",
    "ps",
    "uname",
    "uptime",
    "free",
    "lsmod",
    "lsblk",
    "ip",
    "sensors",
    "lsusb",
    "df",
    "mfetch",
    "rotation",
    "network",
    "memory",
    "mounts",
    "thermal",
    "storage",
    "services",
    "loadavg",
    "interrupts",
    "pressure",
    "vmstat",
    "diskstats",
    "cpufreq",
    "battery",
    "display",
    "input",
    "routes",
    "sockets",
];
pub(crate) fn command(text: &str) -> Option<u8> {
    COMMANDS
        .iter()
        .position(|&name| name == text)
        .map(|v| v as u8)
}
pub(super) fn query(ipc: &UnixDatagram, code: u8) -> io::Result<String> {
    ipc.send(&[b'?', code])?;
    let mut b = [0u8; 8192];
    let size = ipc.recv(&mut b)?;
    String::from_utf8(b[..size].to_vec()).map_err(|_| io::ErrorKind::InvalidData.into())
}
fn fields(rows: &mut Vec<String>, dir: &Path, prefix: &str, names: &[&str]) {
    let mut line = prefix.to_string();
    for name in names {
        let val = crate::read(dir.join(name));
        if !val.is_empty()
            && val.len() <= 100
            && val.bytes().all(|v| v.is_ascii_graphic() || v == b' ')
        {
            line.push_str(&format!(" {name}={val}"));
        }
    }
    rows.push(line);
}
fn devices(rows: &mut Vec<String>, dir: &str, prefix: &str, names: &[&str]) {
    let mut count = 0;
    if let Ok(entries) = fs::read_dir(dir) {
        for item in entries.flatten().take(512) {
            if count == 64 { break; }
            let Some(s) = item.file_name().into_string().ok() else {
                continue;
            };
            if s.starts_with(prefix)
                && s.bytes()
                    .all(|v| v.is_ascii_alphanumeric() || b"_.-:".contains(&v))
            {
                fields(rows, &item.path(), &s, names);
                count += 1;
            }
        }
    }
    rows.push(format!("{dir} count={count}"));
}
pub(crate) fn report(code: u8) -> Option<String> {
    let name = COMMANDS.get(code as usize)?;
    let mut rows = vec![format!("Uke Recovery {} {name}", crate::VERSION)];
    if matches!(code, 0 | 1) {
        for m in [
            "qrtr_smd",
            "qcom_q6v5_pas",
            "ath11k",
            "ath11k_ahb",
            "cfg80211",
            "mac80211",
        ] {
            rows.push(format!("{m}={}", Path::new("/sys/module").join(m).is_dir()));
        }
        devices(
            &mut rows,
            "/sys/class/remoteproc",
            "remoteproc",
            &["name", "state"],
        );
        devices(&mut rows, "/sys/class/ieee80211", "phy", &["index"]);
        devices(
            &mut rows,
            "/sys/class/net",
            "wl",
            &["operstate", "carrier", "flags", "mtu"],
        );
        devices(
            &mut rows,
            "/sys/class/rfkill",
            "rfkill",
            &["type", "soft", "hard"],
        );
    }
    if matches!(code, 0 | 2) {
        fields(
            &mut rows,
            Path::new("/sys/class/power_supply/qcom-battmgr-bat"),
            "battery",
            &[
                "capacity",
                "status",
                "health",
                "temp",
                "voltage_now",
                "current_now",
            ],
        );
        fields(
            &mut rows,
            Path::new("/sys/class/power_supply/qcom-battmgr-usb"),
            "charger",
            &[
                "online",
                "usb_type",
                "voltage_now",
                "current_now",
                "current_max",
            ],
        );
    }
    if matches!(code, 0 | 3) {
        devices(
            &mut rows,
            "/sys/devices/system/cpu/cpufreq",
            "policy",
            &[
                "scaling_governor",
                "scaling_cur_freq",
                "scaling_min_freq",
                "scaling_max_freq",
            ],
        );
    }
    if matches!(code, 0 | 4) {
        devices(&mut rows, "/sys/class/usb_role", "", &["role"]);
        devices(
            &mut rows,
            "/sys/class/udc",
            "",
            &["state", "current_speed", "maximum_speed"],
        );
    }
    if matches!(code, 0 | 5) {
        rows.push(crate::recovery_log::diagnostics());
    }
    match *name {
        "mfetch" => {
            rows.push(format!(
                "POCO Pad X1 / SM7675   Linux {} {}",
                crate::read("/proc/sys/kernel/osrelease"),
                std::env::consts::ARCH
            ));
            rows.push(format!(
                "Uptime {}s   Battery {}%   CPU mode {}",
                crate::read("/proc/uptime")
                    .split_whitespace()
                    .next()
                    .unwrap_or("?"),
                crate::battery(),
                crate::governor::mode()
            ));
            rows.extend(
                crate::read("/proc/meminfo")
                    .lines()
                    .filter(|l| l.starts_with("MemTotal:") || l.starts_with("MemAvailable:"))
                    .map(str::to_owned),
            );
            devices(
                &mut rows,
                "/sys/class/drm",
                "card",
                &["status", "enabled", "modes"],
            );
        }
        "rotation" => {
            fields(&mut rows, Path::new("/sys/bus/platform/devices/firmware:ssc-sensors"),
                "SSC", &["ssc_client_connected", "ssc_service_count", "ssc_declared_sensors",
                    "ssc_discovered_sensors", "ssc_registered_sensors", "ssc_ready_sensors",
                    "ssc_last_error", "ssc_last_error_stage", "ssc_suspended"]);
            rows.push(format!(
                "last sample: {}",
                crate::LAST_ANGLE.load(std::sync::atomic::Ordering::Relaxed)
            ));
            devices(
                &mut rows,
                "/sys/bus/iio/devices",
                "iio:device",
                &[
                    "name",
                    "in_accel_scale",
                    "in_accel_mount_matrix",
                    "in_gravity_scale",
                    "in_gravity_mount_matrix",
                    "buffer/enable",
                ],
            );
        }
        "display" => {
            devices(
                &mut rows,
                "/sys/class/drm",
                "card",
                &["status", "enabled", "modes"],
            );
            devices(
                &mut rows,
                "/sys/class/backlight",
                "",
                &["brightness", "actual_brightness", "max_brightness"],
            );
        }
        "input" => devices(
            &mut rows,
            "/sys/class/input",
            "input",
            &["name", "enabled", "inhibited"],
        ),
        "pressure" => {
            for t in ["cpu", "memory", "io"] {
                rows.push(format!(
                    "{t} {}",
                    crate::read(format!("/proc/pressure/{t}"))
                ))
            }
        }
        "thermal" => devices(
            &mut rows,
            "/sys/class/thermal",
            "thermal_zone",
            &["type", "temp", "mode"],
        ),
        "storage" => devices(&mut rows, "/sys/class/block", "sd", &["size", "ro", "stat"]),
        "cpufreq" => return report(3),
        "battery" => return report(2),
        "memory" | "vmstat" | "diskstats" | "interrupts" | "loadavg" => {
            let key = if *name == "memory" { "meminfo" } else { name };
            rows.extend(
                crate::read(format!("/proc/{key}"))
                    .lines()
                    .take(120)
                    .map(str::to_owned),
            );
        }
        "mounts" => {
            for line in crate::read("/proc/self/mountinfo").lines() {
                if let Some((left, right)) = line.split_once(" - ") {
                    let f: Vec<_> = left.split_whitespace().collect();
                    if f.len() > 5 && !f[4].starts_with("/home/") {
                        rows.push(format!(
                            "{} {} {}",
                            f[4],
                            right.split_whitespace().next().unwrap_or("?"),
                            f[5]
                        ));
                    }
                }
            }
        }
        "services" => {
            for proc in fs::read_dir("/proc").ok()?.flatten() {
                let pid = proc.file_name();
                if !pid.as_encoded_bytes().iter().all(u8::is_ascii_digit) {
                    continue;
                }
                let cmd = crate::read(proc.path().join("comm"));
                if matches!(
                    cmd.as_str(),
                    "init"
                        | "NetworkManager"
                        | "sshd"
                        | "sshd-session"
                        | "sshd-auth"
                        | "wpa_supplicant"
                        | "dbus-daemon"
                        | "dnf5"
                        | "rsync"
                        | "tar"
                        | "e2fsck"
                        | "zstd"
                        | "timeout"
                        | "unshare"
                ) {
                    rows.push(format!("{} {cmd}", pid.to_string_lossy()));
                }
            }
        }
        "sockets" => {
            for t in ["tcp", "tcp6", "udp", "udp6"] {
                for line in crate::read(format!("/proc/net/{t}")).lines().skip(1) {
                    let f: Vec<_> = line.split_whitespace().collect();
                    if f.len() > 3 && (f[3] == "0A" || f[3] == "07") {
                        if let Some((_, port)) = f[1].rsplit_once(':') {
                            if let Ok(port) = u16::from_str_radix(port, 16) {
                                rows.push(format!("{t} port={port} state={}", f[3]));
                            }
                        }
                    }
                }
            }
        }
        "routes" | "network" => {
            // Use kernel IPv4 local entries only. Do not expose neighbouring hosts.
            let fib = crate::read("/proc/net/fib_trie");
            let mut ips = std::collections::BTreeSet::new();
            let mut previous = "";
            for line in fib.lines() {
                if line.contains("/32 host LOCAL") {
                    if let Ok(ip) = previous.parse::<std::net::Ipv4Addr>() {
                        if !ip.is_loopback() {
                            ips.insert(ip);
                        }
                    }
                }
                previous = line.split_whitespace().last().unwrap_or("");
            }
            for ip in ips {
                rows.push(format!("local IPv4={ip}"));
            }
            devices(
                &mut rows,
                "/sys/class/net",
                "wl",
                &[
                    "operstate",
                    "carrier",
                    "mtu",
                    "statistics/rx_bytes",
                    "statistics/tx_bytes",
                    "statistics/rx_errors",
                    "statistics/tx_errors",
                    "statistics/rx_dropped",
                    "statistics/tx_dropped",
                ],
            );
            for line in crate::read("/proc/net/route").lines().skip(1) {
                let fields: Vec<_> = line.split_whitespace().collect();
                if fields.len() > 7 && fields[0].starts_with("wl") {
                    let address = |s: &str| {
                        std::net::Ipv4Addr::from(
                            u32::from_str_radix(s, 16).unwrap_or(0).to_le_bytes(),
                        )
                    };
                    rows.push(format!(
                        "{} dest={} via={} mask={}",
                        fields[0],
                        address(fields[1]),
                        address(fields[2]),
                        address(fields[7])
                    ));
                }
            }
            for line in crate::read("/proc/net/arp").lines().skip(1) {
                let f: Vec<_> = line.split_whitespace().collect();
                if f.len() == 6 && f[5].starts_with("wl") {
                    rows.push(format!("arp {} state={}", f[5], f[2]));
                }
            }
        }
        "ps" => {
            for p in fs::read_dir("/proc")
                .ok()?
                .flatten()
                .filter(|p| {
                    p.file_name()
                        .as_encoded_bytes()
                        .iter()
                        .all(u8::is_ascii_digit)
                })
                .take(512)
            {
                fields(
                    &mut rows,
                    &p.path(),
                    &p.file_name().to_string_lossy(),
                    &["comm"],
                );
            }
        }
        "uname" => rows.push(format!(
            "Linux {} {}",
            crate::read("/proc/sys/kernel/osrelease"),
            std::env::consts::ARCH
        )),
        "uptime" => rows.push(crate::read("/proc/uptime")),
        "free" => rows.extend(
            crate::read("/proc/meminfo")
                .lines()
                .take(16)
                .map(str::to_owned),
        ),
        "lsmod" => rows.extend(
            crate::read("/proc/modules")
                .lines()
                .take(220)
                .map(|s| s.split_whitespace().take(3).collect::<Vec<_>>().join(" ")),
        ),
        "lsblk" => devices(&mut rows, "/sys/block", "", &["size", "ro", "removable"]),
        "ip" => devices(
            &mut rows,
            "/sys/class/net",
            "",
            &["operstate", "carrier", "mtu"],
        ),
        "sensors" => devices(
            &mut rows,
            "/sys/class/thermal",
            "thermal_zone",
            &["type", "temp"],
        ),
        "lsusb" => devices(
            &mut rows,
            "/sys/class/udc",
            "",
            &["state", "current_speed", "maximum_speed"],
        ),
        "df" => rows.push("Use df -h in the local RAM shell for live filesystem capacity".into()),
        _ => {}
    }
    Some(rows.join("\n").chars().take(7500).collect())
}
#[test]
fn fixed_diagnostic_requests() {
    for (i, s) in COMMANDS.iter().enumerate() {
        assert_eq!(command(s), Some(i as u8));
    }
    for s in [
        "cat /etc/shadow",
        "diag x",
        "wifi;reboot",
        "log /proc/cmdline",
        "",
    ] {
        assert_eq!(command(s), None);
    }
    assert!(report(COMMANDS.len() as u8).is_none());
    assert!(report(255).is_none());
    let (parent, child) = UnixDatagram::pair().unwrap();
    std::thread::scope(|scope| {
        scope.spawn(move || {
            let mut b = [0; 2];
            assert_eq!(parent.recv(&mut b).unwrap(), 2);
            assert_eq!(b, *b"?\x01");
            parent.send(b"ok").unwrap();
        });
        assert_eq!(query(&child, 1).unwrap(), "ok");
    });
}

// Parameterized requests use the session-authenticated control socket.
// Never add untrusted bytes to the two-byte PID 1 diagnostic protocol.
pub(super) fn extended(cmd: &str, args: &[&str], live: bool) -> Option<io::Result<String>> {
    if cmd == "dmesg" {
        let mut query = vec!["dmesg"];
        query.extend_from_slice(args);
        return Some(crate::control::request(&query));
    }
    let mut query = vec!["inspect", cmd];
    query.extend_from_slice(args);
    if !crate::probes::inspect_command(cmd, args) {
        return None;
    }
    Some(if live {
        crate::control::request(&query).and_then(|s| {
            if s == "queued; use ukerec wait tools" {
                crate::control::request(&["wait", "tools", "5"])
            } else {
                Ok(s)
            }
        })
    } else {
        crate::probes::run(0, &query)
    })
}

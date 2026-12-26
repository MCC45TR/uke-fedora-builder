// SPDX-License-Identifier: MIT
// The chrooted console can request only these reports from PID 1.
// No user-selected path, command, SSID, address, key or calibration data.
use std::{fs, io, os::unix::net::UnixDatagram, path::Path};
const COMMANDS: [&str; 16] = [
    "diag", "wifi", "power", "cpu", "usb", "log", "ps", "uname", "uptime", "free", "lsmod",
    "lsblk", "ip", "sensors", "lsusb", "df",
];
pub(super) fn command(text: &str) -> Option<u8> {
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
        for item in entries.flatten().take(24) {
            let Some(s) = item.file_name().into_string().ok() else {
                continue;
            };
            if s.starts_with(prefix)
                && s.bytes()
                    .all(|v| v.is_ascii_alphanumeric() || b"_.-".contains(&v))
            {
                fields(rows, &item.path(), &s, names);
                count += 1;
            }
        }
    }
    rows.push(format!("{dir} count={count}"));
}
pub(super) fn report(code: u8) -> Option<String> {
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
                .take(128)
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
        "df" => rows.push("Serial tmpfs capacity 32 MiB, 2048 inodes; du / for file bytes".into()),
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
    assert!(report(16).is_none());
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

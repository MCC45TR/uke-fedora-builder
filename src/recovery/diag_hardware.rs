// SPDX-License-Identifier: MIT
//! Only exported status fields. Never bind, reprobe or change a device.
use super::{bounded, diagnostic, invalid, io, memory, network, observed, paths, read, word, Path};
use crate::probes::{health, UFS};

fn attrs(dir: &Path, keys: &[&str]) -> String {
    keys.iter()
        .filter_map(|k| {
            let v = read(dir.join(k));
            if v.is_empty()
                || v.len() > 512
                || !v.bytes().all(|b| b.is_ascii_graphic() || b == b' ')
            {
                return None;
            }
            Some(format!("{k}={v}"))
        })
        .collect::<Vec<_>>()
        .join(" ")
}
fn scan(dir: &str, prefix: &str, keys: &[&str]) -> Vec<String> {
    let mut rows = vec![];
    for p in paths(dir) {
        let Some(name) = p
            .file_name()
            .and_then(|s| s.to_str())
            .filter(|s| s.starts_with(prefix) && word(s))
        else {
            continue;
        };
        let fields = attrs(&p, keys);
        if !fields.is_empty() {
            rows.push(format!("{name} {fields}"))
        }
        if rows.len() >= 192 {
            break;
        }
    }
    rows
}
const CPU: &str = "/sys/devices/system/cpu";
const FREQ: &str = "/sys/devices/system/cpu/cpufreq";
fn cores() -> String {
    let mut rows = vec![format!(
        "architecture={} {}",
        std::env::consts::ARCH,
        attrs(
            Path::new(CPU),
            &["online", "offline", "possible", "present"]
        )
    )];
    rows.extend(scan(
        CPU,
        "cpu",
        &[
            "topology/core_id",
            "topology/cluster_id",
            "topology/physical_package_id",
            "cpu_capacity",
        ],
    ));
    observed(rows)
}
fn module(name: &str) -> io::Result<String> {
    if !word(name) || name.contains([':', '.']) {
        return Err(invalid());
    }
    let n = name.replace('-', "_");
    let dir = Path::new("/sys/module").join(&n);
    if !dir.is_dir() {
        return Err(io::Error::other("module absent from sysfs"));
    }
    let list = paths(&format!("/sys/module/{n}/holders"));
    let users = list
        .iter()
        .filter_map(|p| p.file_name()?.to_str().filter(|s| word(s)))
        .collect::<Vec<_>>();
    Ok(format!(
        "{n} {} holders={}",
        attrs(
            &dir,
            &[
                "version",
                "initstate",
                "refcnt",
                "coresize",
                "initsize",
                "taint"
            ]
        ),
        users.join(",")
    ))
}
pub(super) fn inspect(a: &[&str]) -> io::Result<String> {
    Ok(match a {
        ["lscpu"] => cores(),
        ["modinfo", name] => module(name)?,
        ["lsusb"] | ["lsusb", "-t"] => {
            let mut rows = scan(
                "/sys/bus/usb/devices",
                "",
                &[
                    "busnum",
                    "devnum",
                    "devpath",
                    "speed",
                    "bDeviceClass",
                    "idVendor",
                    "idProduct",
                    "bInterfaceClass",
                ],
            );
            if a.len() == 1 {
                rows.push(diagnostic("usb"));
            } else {
                // A root hub is usbN. Its children use N-port[.port...]
                // and interface nodes add :configuration.interface.
                rows.sort_by_key(|row| {
                    let name = row.split_ascii_whitespace().next().unwrap_or("");
                    let bus = name
                        .strip_prefix("usb")
                        .unwrap_or_else(|| name.split('-').next().unwrap_or(""));
                    let port = name.split_once('-').map_or("", |(_, v)| v);
                    let (route, interface) = port.split_once(':').unwrap_or((port, ""));
                    (
                        bus.parse::<u32>().unwrap_or(u32::MAX),
                        route.to_owned(),
                        interface.to_owned(),
                    )
                });
                for row in &mut rows {
                    let name = row.split_ascii_whitespace().next().unwrap_or("");
                    let depth = name.split_once('-').map_or(0, |(_, port)| {
                        let route = port.split(':').next().unwrap_or("");
                        route.split('.').count() + usize::from(port.contains(':'))
                    });
                    row.insert_str(0, &"  ".repeat(depth.min(10)));
                }
            }
            observed(rows)
        }
        ["lspci"] => observed(scan(
            "/sys/bus/pci/devices",
            "",
            &["vendor", "device", "class", "revision"],
        )),
        ["lsinput"] => observed(scan(
            "/sys/class/input",
            "event",
            &[
                "device/id/bustype",
                "device/id/vendor",
                "device/id/product",
                "device/capabilities/ev",
                "device/inhibited",
            ],
        )),
        ["rfkill"] | ["rfkill", "list"] => observed(scan(
            "/sys/class/rfkill",
            "rfkill",
            &["type", "soft", "hard"],
        )),
        _ => return Err(invalid()),
    })
}
fn battery_epoch(value: &str) -> Option<[u64; 5]> {
    // Same source-epoch gate used by the Recovery health panel.
    let f: [u64; 12] = value
        .split_ascii_whitespace()
        .map(|w| w.parse().ok())
        .collect::<Option<Vec<_>>>()?
        .try_into()
        .ok()?;
    (f[0] == 1 && f[4..9] == [1, 0, 0, 0, 0] && f[11] != 0)
        .then_some([f[0], f[1], f[2], f[3], f[11]])
}
fn battery(key: &str) -> String {
    let bat = Path::new("/sys/class/power_supply/qcom-battmgr-bat");
    let epoch = || battery_epoch(&read(bat.join("device/uke_battmgr_state")));
    let Some(start) = epoch() else {
        return "battery telemetry unavailable".into();
    };
    let val = match key {
        "health" => attrs(bat, &["health", "present", "status", "capacity"]),
        "cycles" => attrs(bat, &["cycle_count"]),
        "temperature" => read(bat.join("temp"))
            .parse::<i32>()
            .ok()
            .filter(|t| (-400..=1200).contains(t))
            .map_or(String::new(), |v| format!("{:.1} C", v as f64 / 10.)),
        _ => attrs(
            Path::new("/sys/class/power_supply/qcom-battmgr-usb"),
            &[
                "online",
                "usb_type",
                "voltage_now",
                "current_now",
                "current_max",
            ],
        ),
    };
    if epoch() != Some(start) || val.is_empty() {
        "measurement unavailable or source changed".into()
    } else {
        val
    }
}
fn firmware(files: &[&str]) -> String {
    let mut rows = vec!["Recovery firmware inventory (presence only)".into()];
    for f in files {
        let size = std::fs::metadata(Path::new("/lib/firmware").join(f))
            .ok()
            .filter(|m| m.is_file() && m.len() > 0)
            .map(|m| m.len());
        rows.push(format!(
            "{f} {}",
            size.map_or("absent".into(), |n| format!("{n} bytes"))
        ));
    }
    observed(rows)
}
fn signal() -> String {
    let mut rows = vec![];
    for line in bounded("/proc/net/wireless").lines().skip(2) {
        let Some((name, data)) = line.split_once(':') else {
            continue;
        };
        let f: Vec<_> = data.split_whitespace().collect();
        if word(name.trim())
            && f.len() >= 4
            && f[1..4]
                .iter()
                .all(|s| s.trim_end_matches('.').parse::<i32>().is_ok())
        {
            rows.push(format!(
                "{} link={} level={} noise={} (driver units)",
                name.trim(),
                f[1],
                f[2],
                f[3]
            ));
        }
    }
    observed(rows)
}
fn gpu(frequencies: bool) -> String {
    let mut rows = vec![];
    for p in paths("/sys/class/devfreq") {
        let Some(name) = p
            .file_name()
            .and_then(|s| s.to_str())
            .filter(|s| word(s) && s.contains("gpu"))
        else {
            continue;
        };
        let keys: &[&str] = if frequencies {
            &["cur_freq", "min_freq", "max_freq", "available_frequencies"]
        } else {
            &["governor", "cur_freq", "device/power/runtime_status"]
        };
        let state = attrs(&p, keys);
        if !state.is_empty() {
            rows.push(format!("{name} {state}"));
        }
    }
    if !frequencies {
        rows.extend(scan(
            "/sys/class/drm",
            "renderD",
            &["device/power/runtime_status"],
        ));
    }
    observed(rows)
}
fn clocks() -> String {
    // Debugfs is optional. Never mount it or change its access policy.
    let mut rows = vec![];
    for p in paths("/sys/kernel/debug/clk") {
        let Some(name) = p.file_name().and_then(|v| v.to_str()).filter(|v| word(v)) else {
            continue;
        };
        if p.join("clk_rate").is_file() {
            rows.push(name.into());
        }
    }
    observed(rows)
}
pub(super) fn probe(a: &[&str]) -> io::Result<String> {
    Ok(match a {
        ["cpu", "cores"] => cores(),
        ["cpu", "frequencies"] => observed(scan(
            FREQ,
            "policy",
            &[
                "related_cpus",
                "scaling_cur_freq",
                "scaling_min_freq",
                "scaling_max_freq",
                "scaling_available_frequencies",
            ],
        )),
        ["cpu", "governor"] => observed(scan(
            FREQ,
            "policy",
            &[
                "related_cpus",
                "scaling_governor",
                "scaling_available_governors",
            ],
        )),
        ["gpu", "status" | "frequencies"] => gpu(a[1] == "frequencies"),
        ["ram", "status"] => memory(),
        ["ufs", "health"] => health(),
        ["ufs", "gear"] => observed(scan(
            UFS,
            "power_info",
            &[
                "gear",
                "max_gear_rx",
                "max_gear_tx",
                "lane",
                "rate",
                "mode",
                "link_state",
                "dev_pm",
            ],
        )),
        ["battery", "health" | "cycles" | "temperature"] | ["charging", "protocol"] => {
            battery(a[1])
        }
        ["display", "panel"] => {
            let mut rows = vec![diagnostic("display")];
            rows.extend(scan(
                "/sys/bus/mipi-dsi/devices",
                "",
                &["modalias", "panel_health"],
            ));
            observed(rows)
        }
        ["touch", "firmware"] => {
            let mut rows = vec![firmware(&[
                "qcom/uke/touch/csot/normal.bin",
                "qcom/uke/touch/tm/normal.bin",
            ])];
            for p in paths("/sys/bus/spi/devices") {
                let stats = read(p.join("input_stats"));
                let state = stats
                    .split_whitespace()
                    .filter(|s| {
                        s.split_once('=').is_some_and(|(k, v)| {
                            matches!(
                                k,
                                "ready" | "fault" | "suspended" | "panel_ready" | "io_errors"
                            ) && v.parse::<u64>().is_ok()
                        })
                    })
                    .collect::<Vec<_>>();
                if !state.is_empty() {
                    rows.push(state.join(" "));
                }
            }
            observed(rows)
        }
        ["audio", "status"] => {
            let mut rows = scan("/sys/class/sound", "card", &["device/power/runtime_status"]);
            rows.push(format!(
                "ALSA PCM endpoints={}",
                bounded("/proc/asound/pcm").lines().count()
            ));
            observed(rows)
        }
        ["bluetooth", "status"] => {
            let mut rows = scan("/sys/class/bluetooth", "hci", &["power/runtime_status"]);
            rows.extend(
                scan("/sys/class/rfkill", "rfkill", &["type", "soft", "hard"])
                    .into_iter()
                    .filter(|s| s.contains("type=bluetooth")),
            );
            observed(rows)
        }
        ["dsp", "status"] => observed(scan(
            "/sys/class/remoteproc",
            "remoteproc",
            &["name", "state"],
        )),
        ["wifi", "firmware"] => firmware(&[
            "qca6750/wpss.mdt",
            "ath11k/WCN6750/hw1.0/board.bin",
            "ath11k/WCN6750/hw1.0/regdb.bin",
        ]),
        ["wifi", "signal"] => signal(),
        ["wifi", "diagnostics"] => {
            format!("{}\n{}\n{}", diagnostic("wifi"), signal(), network("test"))
        }
        ["network", "test"] => network("test"),
        ["regulators", "list"] => observed(scan(
            "/sys/class/regulator",
            "regulator.",
            &["name", "num_users", "type"],
        )),
        ["clocks", "list"] => clocks(),
        ["thermal", "zones"] => observed(scan(
            "/sys/class/thermal",
            "thermal_zone",
            &["type", "temp", "mode"],
        )),
        _ => return Err(io::Error::other("unknown command; see ukerec help")),
    })
}

#[test]
fn source_epoch_gates_and_modules() {
    assert_eq!(
        battery_epoch("1 2 3 4 1 0 0 0 0 111 222 5"),
        Some([1, 2, 3, 4, 5])
    );
    assert_eq!(battery_epoch("1 2 3 4 1 0 1 0 0 111 222 5"), None);
    assert_eq!(battery_epoch("1 2 3 4 1 0 0 0 0 111 222 0"), None);
    assert!(module("../kernel").is_err());
    assert!(probe(&["cpu", "set"]).is_err());
    assert!(probe(&["regulators", "enable"]).is_err());
    assert!(probe(&["charging", "override"]).is_err());
}

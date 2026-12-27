// SPDX-License-Identifier: MIT
//! Only PID 1 can commit a restart. Validate the named target before tearing
//! down a service. Never guess GPT priorities, Android roles or PMIC values.
use crate::Backend;
use std::{path::Path, time::Duration};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Target {
    Normal,
    Linux,
    Android,
    Slot(i32),
    Recovery,
    Bootloader,
    Off,
    Rescue,
}
use Target::*;
fn parse(arg: &str) -> Option<Target> {
    Some(match arg {
        "system" | "normal" => Normal,
        "linux" | "fedora" => Linux,
        "android" => Android,
        "A" | "a" => Slot(1),
        "B" | "b" => Slot(2),
        "recovery" => Recovery,
        "fastboot" | "bootloader" => Bootloader,
        "poweroff" | "shutdown" => Off,
        "rescue" => Rescue,
        _ => return None,
    })
}
fn mode_available(name: &str) -> bool {
    let path = Path::new("/sys/bus/platform/drivers/nvmem-reboot-mode/soc:reboot_reason/of_node");
    path.canonicalize()
        .is_ok_and(|p| p == Path::new("/sys/firmware/devicetree/base/soc/reboot_reason"))
        && crate::read(path.join("compatible")) == "nvmem-reboot-mode"
        && std::fs::metadata(path.join(format!("mode-{name}")))
            .is_ok_and(|m| m.is_file() && m.len() == 4)
}
fn adapter(target: Target, current: i32) -> Option<&'static str> {
    match target {
        Slot(n) if current != n => Some(if n == 1 { "a" } else { "b" }),
        Rescue => Some("rescue"),
        Android => Some("android"),
        _ => None,
    }
}
fn admit(b: &Backend, t: Target) -> Result<(), &'static str> {
    if std::process::id() != 1
        || !crate::repair::local_allowed()
        || crate::usb::owner(b).is_none()
        || !b.touched
        || b.layout_frozen
        || b.detached.is_some()
        || b.provision_media
        || b.fs_job.is_some()
        || b.session.is_some()
        || b.file_usb
        || b.adb.is_some()
        || ((b.sharing || b.repair_active) && !b.network_active)
        || (b.network_active && !b.network_owner.is_some_and(|(uid,_)|Some(uid)==crate::usb::owner(b)))
    {
        return Err("close other services first");
    }
    if matches!(t, Recovery | Bootloader)
        && !mode_available(if t == Recovery {
            "recovery"
        } else {
            "bootloader"
        })
    {
        return Err("kernel reboot mode unavailable");
    }
    if matches!(t, Slot(_) | Rescue | Linux | Android)
        && (!matches!(b.slot, 1 | 2)
            || b.device.is_none()
            || b.device != crate::partition()
            || b.standalone())
    {
        return Err("verified installation and active slot required");
    }
    if t == Linux {
        let part = b
            .device
            .as_deref()
            .and_then(|dev| dev.strip_prefix("/dev/"))
            .unwrap_or("");
        let label = crate::read(format!("/sys/class/block/{part}/uevent"));
        if !label.lines().any(|l| l == "PARTNAME=userdata") {
            return Err("mixed layout requires a verified Linux boot selector");
        }
    }
    if let Some(target) = adapter(t, b.slot) {
        if !Path::new("/bin/uke-recovery-boot").is_file()
            || !crate::run("/bin/uke-recovery-boot", &["check", target])
        {
            return Err("offline boot selector unavailable or target not verified");
        }
    }
    Ok(())
}
pub(super) fn check(b: &Backend, arg: &str) -> String {
    let Some(t) = parse(arg) else {
        return "error: invalid reboot target".into();
    };
    match admit(b, t) {
        Ok(()) => format!("ready: {t:?}"),
        Err(e) => format!("error: {e}"),
    }
}
pub(super) fn commit(b: &mut Backend, arg: &str) {
    let Some(t) = parse(arg) else { return };
    if admit(b, t).is_err() {
        return;
    }
    // The serial worker must finish writing its response before USB unbind.
    std::thread::sleep(Duration::from_millis(400));
    b.serial = None;
    b.logout();
    if b.layout_frozen || b.file_rw || b.file_usb {
        return;
    }
    if let Some(target) = adapter(t, b.slot) {
        if !["check", "select", "verify"]
            .iter()
            .all(|op| crate::run("/bin/uke-recovery-boot", &[op, target]))
        {
            return;
        }
    }
    crate::recovery_log::note(&format!("serial restart requested {t:?}"));
    unsafe {
        crate::sync();
    }
    crate::recovery_log::flush("serial restart after sync");
    unsafe {
        match t {
            Bootloader | Recovery => {
                #[cfg(target_arch = "aarch64")]
                {
                    unsafe extern "C" {
                        fn syscall(n: i64, ...) -> i64;
                    }
                    let name = if t == Bootloader {
                        c"bootloader"
                    } else {
                        c"recovery"
                    };
                    syscall(
                        142,
                        0xfee1dead_u32,
                        0x28121969_u32,
                        0xa1b2c3d4_u32,
                        name.as_ptr(),
                    );
                }
            }
            Off => {
                crate::reboot(0x4321fedc);
            }
            _ => {
                crate::reboot(0x01234567);
            }
        }
    }
}
#[test]
fn strict_destinations() {
    for (word, target) in [
        ("linux", Linux),
        ("android", Android),
        ("fastboot", Bootloader),
        ("bootloader", Bootloader),
        ("recovery", Recovery),
        ("A", Slot(1)),
        ("b", Slot(2)),
        ("shutdown", Off),
    ] {
        assert_eq!(parse(word), Some(target));
        assert!(check(&Backend::default(), word).starts_with("error:"));
    }
    for s in [
        "",
        "-f",
        "fastbootd",
        "recovery now",
        "linux\tA",
        "edl",
        "a/b",
        "system;id",
    ] {
        assert_eq!(parse(s), None);
    }
    assert_eq!(adapter(Slot(1), 2), Some("a"));
    assert_eq!(adapter(Slot(2), 2), None);
}

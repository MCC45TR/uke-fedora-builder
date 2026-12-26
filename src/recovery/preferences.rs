// SPDX-License-Identifier: MIT
use crate::read;
use std::path::Path;
fn select_model(sku: &str, dt: &str) -> &'static str {
    match sku {
        "ukepgl" => "POCO Pad X1",
        _ if dt == "POCO Pad X1" => "POCO Pad X1",
        _ if dt == "Xiaomi Pad 7" => "Xiaomi Pad 7",
        _ => "Uke Recovery",
    }
}
pub fn model() -> &'static str {
    let config = read("/proc/bootconfig");
    let sku = config
        .lines()
        .find_map(|line| {
            let (k, v) = line.split_once('=')?;
            (k.trim() == "androidboot.product.hardware.sku").then_some(v.trim().trim_matches('"'))
        })
        .unwrap_or("");
    select_model(sku, &read("/proc/device-tree/model"))
}
#[no_mangle]
extern "C" fn product_name() -> *const std::ffi::c_char {
    match model() {
        "POCO Pad X1" => c"POCO Pad X1".as_ptr(),
        "Xiaomi Pad 7" => c"Xiaomi Pad 7".as_ptr(),
        _ => c"Uke Recovery".as_ptr(),
    }
}
#[no_mangle]
extern "C" fn use_turkish() -> bool {
    if std::process::id() == 1
        && Path::new("/system/etc/locale.conf")
            .symlink_metadata()
            .is_ok_and(|m| m.is_file() && m.len() < 4096)
    {
        let installed = read("/system/etc/locale.conf");
        return installed.lines().any(|l| {
            l.strip_prefix("LANG=")
                .is_some_and(|v| v.trim_matches('"').starts_with("tr_"))
        });
    }
    false
}
#[test]
fn identity() {
    assert_eq!(select_model("ukepgl", "Xiaomi Pad 7"), "POCO Pad X1");
    assert_eq!(select_model("", "Xiaomi Pad 7"), "Xiaomi Pad 7");
    assert_eq!(select_model("", "private"), "Uke Recovery");
}

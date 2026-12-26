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
#[test]
fn identity() {
    assert_eq!(select_model("ukepgl", "Xiaomi Pad 7"), "POCO Pad X1");
    assert_eq!(select_model("", "Xiaomi Pad 7"), "Xiaomi Pad 7");
    assert_eq!(select_model("", "private"), "Uke Recovery");
}

fn locale_value(source: &str) -> &str {
    source
        .lines()
        .find_map(|line| line.trim().strip_prefix("LANG="))
        .map(|value| value.trim().trim_matches(['"', '\'']))
        .filter(|value| {
            !value.is_empty()
                && value.len() <= 64
                && value
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"._@-".contains(&c))
        })
        .unwrap_or("en")
}

#[no_mangle]
extern "C" fn system_locale() -> *const std::ffi::c_char {
    static LANG: std::sync::OnceLock<std::ffi::CString> = std::sync::OnceLock::new();
    LANG.get_or_init(|| {
        let path = "/system/etc/locale.conf";
        let source = if std::process::id() == 1
            && Path::new(path)
                .symlink_metadata()
                .is_ok_and(|m| m.is_file() && m.len() < 4096)
        {
            read(path)
        } else {
            String::new()
        };
        std::ffi::CString::new(locale_value(&source)).unwrap()
    })
    .as_ptr()
}

#[test]
fn locale_syntax() {
    assert_eq!(
        locale_value("#LANG=fr\nLANG=\"sr_RS.UTF-8@latin\""),
        "sr_RS.UTF-8@latin"
    );
    assert_eq!(locale_value("LANG=../foo"), "en");
    assert_eq!(locale_value("LANG=de\0junk"), "en");
}

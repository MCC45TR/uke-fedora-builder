// SPDX-License-Identifier: MIT
//! A declared ZIP profile is never authority to write partitions.
use std::{fs::File, io, os::fd::BorrowedFd};

fn invalid() -> io::Error {
    io::ErrorKind::InvalidData.into()
}
fn describe(manifest: &str, plan: &str) -> io::Result<String> {
    let map = crate::usb::tools::text::json::manifest(manifest)?;
    let get = |k: &str| map.get(k).map(String::as_str).ok_or_else(invalid);
    if get("device")? != "uke"
        || get("architecture")? != "aarch64"
        || get("distribution")? != "fedora"
        || get("target")? != "image"
    {
        return Err(invalid());
    }
    let one = |k: &str, allowed: &[&str]| {
        get(k).and_then(|s| allowed.contains(&s).then_some(s).ok_or_else(invalid))
    };
    let desktop = match get("desktop")? {
        "kde" | "kde-plasma" => "KDE Plasma",
        "plasma-mobile" | "kde-mobile" => "Plasma Mobile",
        "gnome" => "GNOME",
        _ => return Err(invalid()),
    };
    let (mode, part) = match get("mode")? {
        "singleboot" => ("LinuxOnly", "userdata"),
        "singleboot-ab" => ("LinuxOnlyAB", "userdata"),
        "multiboot" => ("Linux+Android", "linux"),
        _ => return Err(invalid()),
    };
    let release = one("fedora_release", &["rawhide", "45", "44"])?;
    let channel = one("channel", &["stable", "dev", "unstable", "testing"])?;
    let shell = one("default_shell", &["bash", "fish", "zsh"])?;
    let fs = one("filesystem", &["ext4", "btrfs", "xfs", "f2fs", "zfs"])?;
    let kernel = get("kernel_release")?;
    if get("partition")? != part
        || !(3..=80).contains(&kernel.len())
        || !kernel
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".+_-".contains(&b))
    {
        return Err(invalid());
    }
    let mut lines = plan.lines().map(str::trim).filter(|s| !s.is_empty());
    if lines.next() != Some("version 1") {
        return Err(invalid());
    }
    let actions = lines.collect::<Vec<_>>();
    let targets = match &actions[..] {
        ["flash super super.img", "flash userdata userdata.img", "flash dtbo dtbo.img", "flash boot boot.img"]
            if part == "userdata" =>
        {
            "super · userdata · dtbo · boot"
        }
        ["flash super super.img", "flash userdata userdata.img", "flash dtbo_a dtbo.img", "flash dtbo_b dtbo.img", "flash boot_a boot-a.img", "flash boot_b boot-b.img"]
            if part == "userdata" =>
        {
            "super · userdata · dtbo A+B · boot A+B"
        }
        _ => "E_ZIP_LAYOUT",
    };
    Ok(format!(
        "Fedora {release} · {channel} · {desktop}\n{shell} · {fs} · {mode}\n{kernel}\n{targets}"
    ))
}

fn inspect(file: &File) -> io::Result<String> {
    let (manifest, plan) = crate::files::fastboot_fields(file)?;
    describe(&manifest, &plan)
}
#[no_mangle]
extern "C" fn fastboot_profile(fd: i32, out: *mut u8, len: usize) -> i32 {
    if fd < 0 || out.is_null() {
        return 1;
    }
    let Ok(copy) = unsafe { BorrowedFd::borrow_raw(fd) }.try_clone_to_owned() else {
        return 1;
    };
    let Ok(profile) = inspect(&File::from(copy)) else {
        return 1;
    };
    if profile.len() >= len {
        return 1;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(profile.as_ptr(), out, profile.len());
        *out.add(profile.len()) = 0;
    }
    0
}
#[test]
#[ignore = "requires a local Fastboot ZIP"]
fn ram_zip_profile() {
    let input = File::open(std::env::var_os("UKE_TEST_FASTBOOT").unwrap()).unwrap();
    let s = inspect(&input).unwrap();
    assert!(s.contains(&std::env::var("UKE_TEST_DESKTOP").unwrap()));
    assert!(!s.contains("E_ZIP_LAYOUT"));
    println!("{s}");
}
#[test]
fn reject_spoofed_fields() {
    let manifest = r#"{"device":"uke","architecture":"aarch64","distribution":"fedora","target":"image","desktop":"gnome","mode":"singleboot","fedora_release":"rawhide","channel":"dev","default_shell":"bash","filesystem":"ext4","kernel_release":"7.4.0","partition":"userdata"}"#;
    let plan="version 1\nflash super super.img\nflash userdata userdata.img\nflash dtbo dtbo.img\nflash boot boot.img";
    assert!(describe(manifest, plan).unwrap().contains("GNOME"));
    assert!(describe(manifest, &format!("{plan}\nreboot"))
        .unwrap()
        .ends_with("E_ZIP_LAYOUT"));
    for replacement in ["kde\\nflash", "xx", r#"kde","desktop":"gnome"#] {
        assert!(describe(&manifest.replace("gnome", replacement), plan).is_err());
    }
}

#[no_mangle]
extern "C" fn fastboot_compatibility(fd: i32) -> i32 {
    if fd < 0 {
        return 2;
    }
    let Ok(copy) = unsafe { BorrowedFd::borrow_raw(fd) }.try_clone_to_owned() else {
        return 2;
    };
    let Ok((manifest, plan)) = crate::files::fastboot_fields(&File::from(copy)) else {
        return 2;
    };
    if describe(&manifest, &plan).is_err() {
        return 2;
    }
    let Ok(map) = crate::usb::tools::text::json::manifest(&manifest) else {
        return 2;
    };
    map.get("kernel_release")
        .map(|v| crate::online::zip_compatibility(v))
        .unwrap_or(2)
}

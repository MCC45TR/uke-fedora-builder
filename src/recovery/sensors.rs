// SPDX-License-Identifier: MIT
//! Start the installed Fedora FastRPC listeners only after a local admin login.
//! The supervisor releases all disk mounts before either listener is executed.
use std::{
    ffi::CString,
    fs::{self, File, Permissions},
    io::{self, Read, Write},
    os::unix::{
        fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt},
        net::{UnixDatagram, UnixStream},
        process::CommandExt,
    },
    path::Path,
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};
const BASE: &str = "/run/ssc";
const DEVICE: &str = "/sys/bus/platform/devices/firmware:ssc-sensors";
const TPPE: &str = "242181638b6f0ae6171244b50bf80b277383b00fb1fa8b82856ec703486cab7e";
const LISTENER: &str = "/usr/libexec/uke-control/fastrpc-session";
const LIBS: &[&str] = &[
    "libadsp_default_listener.so.1",
    "libadsprpc.so.1",
    "libbsd.so.0",
    "libmd.so.0",
    "libyaml-0.so.2",
    "libm.so.6",
    "libc.so.6",
    "libgcc_s.so.1",
    "libsystemd.so.0",
    "uke-control/libuke-fastrpc-notify.so",
];
unsafe extern "C" {
    fn unshare(flags: i32) -> i32;
    fn chroot(dir: *const std::ffi::c_char) -> i32;
    fn chdir(dir: *const std::ffi::c_char) -> i32;
    fn close_range(low: u32, high: u32, flags: u32) -> i32;
}
fn require(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::ErrorKind::PermissionDenied.into())
    }
}
fn check(n: i32) -> io::Result<()> {
    if n < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}
fn mount(src: &str, dst: &str, ty: &str, flags: usize, data: &str) -> io::Result<()> {
    if crate::mount_fs(src, dst, ty, flags, data) {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}
fn detach(path: &str) -> io::Result<()> {
    let target = CString::new(path).unwrap();
    check(unsafe { crate::umount(target.as_ptr()) })
}
fn data_copy(src: &Path, dst: &Path, depth: u8) -> io::Result<()> {
    let m = fs::symlink_metadata(src)?;
    require(depth <= 8 && !m.file_type().is_symlink())?;
    if m.is_dir() {
        fs::create_dir_all(dst)?;
        fs::set_permissions(dst, Permissions::from_mode(0o700))?;
        for e in fs::read_dir(src)? {
            let e = e?;
            data_copy(&e.path(), &dst.join(e.file_name()), depth + 1)?;
        }
    } else {
        require(m.is_file() && m.len() <= 2 << 20)?;
        let mut buf = Vec::new();
        File::options()
            .read(true)
            .custom_flags(0x20000)
            .open(src)?
            .take((2 << 20) + 1)
            .read_to_end(&mut buf)?;
        require(buf.len() <= 2 << 20)?;
        fs::create_dir_all(dst.parent().unwrap())?;
        let mut out = File::options()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(dst)?;
        out.write_all(&buf)?;
        require(fs::read(dst)? == buf)?;
    }
    Ok(())
}
fn installed(name: &str) -> io::Result<std::path::PathBuf> {
    let source = Path::new("/system").join(name);
    let real = source.canonicalize()?;
    require(real.starts_with("/system/usr"))?;
    for p in real.ancestors().take_while(|p| *p != Path::new("/system")) {
        let m = fs::symlink_metadata(p)?;
        require(m.uid() == 0 && m.mode() & 0o022 == 0)?;
    }
    Ok(real)
}
fn elf(name: &str) -> io::Result<()> {
    let src = installed(name)?;
    let m = fs::metadata(&src)?;
    require(m.is_file() && m.len() < 12 << 20)?;
    let dst = Path::new(BASE).join(name);
    fs::create_dir_all(dst.parent().unwrap())?;
    let bytes = fs::read(src)?;
    require(bytes.starts_with(b"\x7fELF\x02\x01") && bytes.get(18..20) == Some(&[183, 0]))?;
    fs::write(&dst, bytes)?;
    fs::set_permissions(dst, Permissions::from_mode(0o500))
}
fn prepare(stage: &mut i32) -> io::Result<()> {
    mount(
        "tmpfs",
        "/run",
        "tmpfs",
        2 | 4 | 8,
        "mode=0700,size=4m,noswap",
    )?;
    fs::create_dir(BASE)?;
    mount("tmpfs", BASE, "tmpfs", 2 | 4, "mode=0700,size=48m,noswap")?;
    let base = Path::new(BASE);
    for d in [
        "proc",
        "sys/devices/soc0",
        "dev/dma_heap",
        "run",
        "tmp",
        "system",
        "odm/etc/sensors",
        "persist/sensors/registry",
    ] {
        fs::create_dir_all(base.join(d))?;
    }
    for d in ["lib", "lib64"] {
        std::os::unix::fs::symlink(format!("usr/{d}"), base.join(d))?;
    }
    std::os::unix::fs::symlink("/vendor", base.join("system/vendor"))?;
    elf("usr/lib/ld-linux-aarch64.so.1")?;
    elf(&LISTENER[1..])?;
    for l in LIBS {
        elf(&format!("usr/lib64/{l}"))?;
    }
    data_copy(
        &installed("usr/share/uke-sensors/odm")?,
        &base.join("vendor/etc/sensors/config"),
        0,
    )?;
    data_copy(
        &installed("usr/share/uke-sensors/sns_reg.conf")?,
        &base.join("vendor/etc/sensors/sns_reg_config"),
        0,
    )?;
    std::os::unix::fs::symlink(
        "/vendor/etc/sensors/config",
        base.join("odm/etc/sensors/config"),
    )?;
    let plugin = installed("usr/lib/firmware/qcom/uke/sensors/sns_tppe.so")?;
    require(
        fs::metadata(&plugin)?.len() == 270672
            && crate::adsp::digest(&fs::read(&plugin)?).as_deref() == Some(TPPE),
    )?;
    data_copy(&plugin, &base.join("usr/lib/qcom/adsp/sns_tppe.so"), 0)?;
    detach("/system")?;
    // PID 1 can now switch the Fedora mount without racing this namespace.
    io::stdout().write_all(b"R")?;
    io::stdout().flush()?;
    for (index, f) in [
        "hw_platform",
        "platform_subtype",
        "platform_subtype_id",
        "platform_version",
        "soc_id",
        "revision",
    ]
    .into_iter()
    .enumerate()
    {
        *stage = 21 + index as i32;
        data_copy(
            &Path::new("/sys/devices/soc0").join(f),
            &base.join("sys/devices/soc0").join(f),
            0,
        )?;
    }
    // Copy only the registry. No journal replay, no writable persist mount,
    // no path to the original data from the listener's chroot.
    *stage = 11;
    let dev = crate::recovery_log::persist_device(Path::new("/sys/class/block"))
        .ok_or(io::ErrorKind::NotFound)?;
    let reg = "/run/ssc/persist/sensors/registry";
    mount(
        "tmpfs",
        reg,
        "tmpfs",
        2 | 4 | 8,
        "mode=0700,size=12m,noswap",
    )?;
    fs::create_dir("/run/source")?;
    *stage = 12;
    mount(&dev, "/run/source", "ext4", 1 | 2 | 4 | 8, "noload")?;
    *stage = 13;
    let source = Path::new("/run/source/sensors/registry");
    require(source.canonicalize()? == source && source.is_dir())?;
    data_copy(source, Path::new(reg), 0)?;
    require(fs::read_dir(reg)?.next().is_some())?;
    *stage = 14;
    detach("/run/source")?;
    *stage = 15;
    for name in ["null", "zero", "urandom", "dma_heap/system", "fastrpc-adsp"] {
        *stage += 1;
        let dev = format!("/dev/{name}");
        require(fs::symlink_metadata(&dev)?.file_type().is_char_device())?;
        let dst = format!("{BASE}{dev}");
        File::create_new(&dst)?;
        mount(&dev, &dst, "", 4096, "")?;
    }
    Ok(())
}
struct Listener(Child);
impl Drop for Listener {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn start(which: &str) -> io::Result<Listener> {
    let path = format!("{BASE}/run/{which}");
    let notify = UnixDatagram::bind(&path)?;
    notify.set_read_timeout(Some(Duration::from_secs(1)))?;
    let mut cmd = Command::new(LISTENER);
    cmd.arg(which)
        .env_clear()
        .env("UKE_FASTRPC_NOTIFY", "listener-v1")
        .env(
            "LD_PRELOAD",
            "/usr/lib64/uke-control/libuke-fastrpc-notify.so",
        )
        .env("ADSP_LIBRARY_PATH", "/usr/lib/qcom/adsp")
        .env("NOTIFY_SOCKET", format!("/run/{which}"))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    unsafe {
        cmd.pre_exec(|| {
            check(crate::prctl(1, 9usize, 0usize, 0usize, 0usize))?;
            check(close_range(3, u32::MAX, 4))?;
            check(unshare(0x20000))?;
            check(crate::mount(
                c"".as_ptr(),
                c"/run/ssc".as_ptr(),
                c"".as_ptr(),
                32 | 4096 | 1 | 2 | 4,
                c"".as_ptr(),
            ))?;
            check(chroot(c"/run/ssc".as_ptr().cast()))?;
            check(chdir(c"/".as_ptr().cast()))?;
            check(crate::prctl(38, 1usize, 0usize, 0usize, 0usize))?;
            check(crate::prctl(28, 3usize, 0usize, 0usize, 0usize))?;
            for cap in 0usize..=40 {
                check(crate::prctl(24, cap, 0usize, 0usize, 0usize))?;
            }
            Ok(())
        });
    }
    let mut proc = Listener(cmd.spawn()?);
    let until = Instant::now() + Duration::from_secs(30);
    let mut msg = [0u8; 256];
    while Instant::now() < until && proc.0.try_wait()?.is_none() {
        match notify.recv(&mut msg) {
            Ok(n) if &msg[..n] == b"READY=1" => return Ok(proc),
            Ok(_) => (),
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock
                        | io::ErrorKind::TimedOut
                        | io::ErrorKind::Interrupted
                ) =>
            {
                ()
            }
            Err(e) => return Err(e),
        }
    }
    Err(io::ErrorKind::TimedOut.into())
}
pub fn supervise() -> i32 {
    if !crate::repair::local_allowed()
        || fs::read_link("/proc/1/exe").ok().as_deref() != Some(Path::new("/init"))
        || std::env::current_exe().ok().as_deref() != Some(Path::new("/init"))
    {
        return 1;
    }
    let mut stage = 2;
    if prepare(&mut stage).is_err() {
        return stage;
    }
    let Ok(mut root) = start("root") else {
        return 3;
    };
    let Ok(mut sensors) = start("sensors") else {
        return 4;
    };
    loop {
        std::thread::sleep(Duration::from_secs(10));
        for item in [&mut root, &mut sensors] {
            if !matches!(item.0.try_wait(), Ok(None)) {
                return 5;
            }
        }
    }
}
pub fn begin() -> io::Result<Child> {
    require(
        std::process::id() == 1 && Path::new(DEVICE).is_dir() && crate::repair::local_allowed(),
    )?;
    let mut c = Command::new("/init");
    let (mut parent, child) = UnixStream::pair()?;
    parent.set_read_timeout(Some(Duration::from_secs(2)))?;
    let out: std::os::fd::OwnedFd = child.into();
    c.arg("--sensor-service")
        .env_clear()
        .stdin(Stdio::null())
        .stdout(out)
        .stderr(Stdio::null());
    unsafe {
        c.pre_exec(|| {
            check(close_range(3, u32::MAX, 4))?;
            check(unshare(0x20000 | 0x40000000))?;
            check(crate::mount(
                c"".as_ptr(),
                c"/".as_ptr(),
                c"".as_ptr(),
                0x40000 | 0x4000,
                c"".as_ptr(),
            ))?;
            Ok(())
        });
    }
    let mut supervisor = c.spawn()?;
    drop(c);
    let mut receipt = [0u8];
    if parent.read_exact(&mut receipt).is_err() || receipt != *b"R" {
        let _ = supervisor.kill();
        let _ = supervisor.wait();
        return Err(io::ErrorKind::NotConnected.into());
    }
    Ok(supervisor)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn registry_copy_rejects_links_and_overwrite() {
        let p = std::env::temp_dir().join(format!("uke-ssc-{}", std::process::id()));
        fs::create_dir(&p).unwrap();
        fs::write(p.join("input"), "test").unwrap();
        data_copy(&p.join("input"), &p.join("dest"), 0).unwrap();
        assert!(data_copy(&p.join("input"), &p.join("dest"), 0).is_err());
        std::os::unix::fs::symlink("input", p.join("link")).unwrap();
        assert!(data_copy(&p.join("link"), &p.join("out"), 0).is_err());
        fs::remove_dir_all(p).unwrap();
    }
}

// SPDX-License-Identifier: MIT
mod adsp;
mod sensors;
mod restart;
mod auth;
mod mobile_account;
mod counter;
mod governor;
mod care;
mod compose;
mod console;
mod deploy;
mod runtime_rpm;
mod runtime_ab;
mod runtime_boot;
mod encrypted;
mod fedora;
mod files;
mod fastboot_profile;
mod firmware;
mod images;
mod maintenance;
mod mtp;
mod network;
mod online;
mod recovery_log;
mod preferences;
mod ramnet;
mod remote;
mod repair;
mod reset;
mod usb;
mod control;
mod toolbox;
mod probes;
mod partition;
mod monitor;
mod memory;
mod rescue;
mod client;
mod vault;
mod volume;
mod wifi;
use std::{
    ffi::{c_char, c_void, CStr, CString},
    fs,
    os::unix::fs::FileTypeExt,
    path::Path,
    process::Command,
    time::{Duration, Instant},
};
const ROOT: &str = "/system";
fn observed(cmd: &str, config: &str) -> i32 {
    let mut cfg = config
        .lines()
        .filter_map(|s| s.split_once('='))
        .filter(|(k, _)| k.trim() == "androidboot.slot_suffix");
    let first = slot(cmd);
    let Some((_, v)) = cfg.next() else {
        return first;
    };
    let other = match v.trim() {
        "_a" | "\"_a\"" => 1,
        "_b" | "\"_b\"" => 2,
        _ => 0,
    };
    if cfg.next().is_some()
        || cmd
            .split_whitespace()
            .any(|t| t.starts_with("androidboot.slot_suffix="))
            && first != other
    {
        0
    } else {
        other
    }
}
fn partition() -> Option<String> {
    use std::os::unix::fs::MetadataExt;
    let ufs = Path::new("/sys/devices/platform/soc/1d84000.ufshc");
    if ufs.join("driver").canonicalize().ok()? != Path::new("/sys/bus/platform/drivers/ufshcd-qcom")
    {
        return None;
    }
    let mut devices = vec![];
    for entry in fs::read_dir("/sys/class/block").ok()? {
        let path = entry.ok()?.path();
        if !path.join("partition").exists() {
            continue;
        }
        let values = fs::read_to_string(path.join("uevent")).ok()?;
        let field = |name: &str| values.lines().find_map(|s| s.strip_prefix(name));
        if !matches!(field("PARTNAME="), Some("linux" | "userdata")) {
            continue;
        }
        let node = path.canonicalize().ok()?;
        let name = field("DEVNAME=")?;
        let device = format!("/dev/{name}");
        let m = fs::symlink_metadata(&device).ok()?;
        let major = field("MAJOR=")?.parse::<u64>().ok()?;
        let minor = field("MINOR=")?.parse::<u64>().ok()?;
        let dev = format!("{major}:{minor}");
        let sectors = read(node.join("size")).parse::<u64>().ok()?;
        if !node.starts_with(ufs)
            || !name.starts_with("sd")
            || node.file_name()?.to_str()? != name
            || field("DEVTYPE=")? != "partition"
            || field("PARTN=")? != read(node.join("partition"))
            || read(node.parent()?.join("queue/logical_block_size")) != "4096"
            || read(node.join("dev")) != dev
            || Path::new("/sys/dev/block").join(dev).canonicalize().ok()? != node
            || !m.file_type().is_block_device()
            || major > 4095
            || minor > 1_048_575
            || m.rdev() != (major << 8) | (minor & 255) | ((minor & !255) << 12)
            || sectors == 0
            || sectors % 8 != 0
            || sectors > 4294967296
            || fs::read_dir(node.join("holders")).ok()?.next().is_some()
        {
            return None;
        }
        devices.push((
            field("PARTNAME=")?.to_owned(),
            node.parent()?.to_str()?.to_owned(),
            device,
        ))
    }
    choose_partition(devices)
}
fn choose_partition(mut devices: Vec<(String, String, String)>) -> Option<String> {
    devices.sort();
    match devices.as_slice() {
        [(label, _, path)] if matches!(label.as_str(), "linux" | "userdata") => Some(path.clone()),
        [(first, a, path), (second, b, _)]
            if first == "linux" && second == "userdata" && a == b =>
        {
            Some(path.clone())
        }
        _ => None,
    }
}
const VERSION: &str = "3.22.2";
unsafe extern "C" {
    fn getppid() -> i32;
    #[cfg(not(test))]
    fn report_install() -> i32;
    fn display(b: *mut c_void, font: *const c_char, preview: i32) -> i32;
    fn panel_trace() -> *const c_char;
    fn storage(available: i32) -> u64;
    fn mount(
        source: *const c_char,
        target: *const c_char,
        kind: *const c_char,
        flags: usize,
        data: *const c_char,
    ) -> i32;
    fn umount(target: *const c_char) -> i32;
    fn sync();
    fn reboot(cmd: i32) -> i32;
    fn prctl(option: i32, ...) -> i32;
}
fn mount_fs(dev: &str, target: &str, kind: &str, flags: usize, opts: &str) -> bool {
    let [a, b, c, d] = [dev, target, kind, opts].map(|s| CString::new(s).unwrap());
    unsafe { mount(a.as_ptr(), b.as_ptr(), c.as_ptr(), flags, d.as_ptr()) == 0 }
}
fn read(path: impl AsRef<Path>) -> String {
    fs::read_to_string(path)
        .unwrap_or_default()
        .trim_end_matches(['\n', '\0'])
        .to_owned()
}
fn run(tool: &str, args: &[&str]) -> bool {
    Command::new(tool)
        .env_clear()
        .env("PATH", "/bin")
        .args(args)
        .status()
        .is_ok_and(|s| s.success())
}
fn installed(dev: &str) -> bool {
    if !volume::mount(dev, 15) {
        return false;
    }
    let valid = ["/system/usr", "/system/usr/lib"]
        .iter()
        .all(|p| Path::new(p).symlink_metadata().is_ok_and(|m| m.is_dir()))
        && Path::new("/system/etc")
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir())
        && Path::new("/system/usr/lib/fedora-release")
            .symlink_metadata()
            .is_ok_and(|m| m.is_file())
        && read("/system/usr/lib/fedora-release").starts_with("Fedora ")
        && Path::new("/system/home")
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir());
    if !valid {
        unsafe {
            umount(c"/system".as_ptr());
        }
    }
    valid
}
fn date_ready() -> bool {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .is_ok_and(|d| d.as_secs() >= 20000 * 86400)
}
fn slot(cmd: &str) -> i32 {
    let mut values = cmd
        .split_whitespace()
        .filter_map(|s| s.strip_prefix("androidboot.slot_suffix="));
    match (values.next(), values.next()) {
        (Some("_a"), None) => 1,
        (Some("_b"), None) => 2,
        _ => 0,
    }
}
fn battery() -> i32 {
    read("/sys/class/power_supply/qcom-battmgr-bat/capacity")
        .parse()
        .ok()
        .filter(|n| (0..=100).contains(n))
        .unwrap_or(-1)
}
static LAST_ANGLE:std::sync::atomic::AtomicI32=std::sync::atomic::AtomicI32::new(-2);
fn sample(path: &Path) -> Option<i32> {
    let kind = match read(path.join("name")).as_str() {
        "uke-ssc-gravity" => "gravity",
        "uke-ssc-accel" => "accel",
        _ => return None,
    };
    let get = |name: &str| read(path.join(name.replace("accel",kind))).parse::<f64>().ok();
    let scale = get("in_accel_scale")?;
    let raw = [
        get("in_accel_x_raw")?,
        get("in_accel_y_raw")?,
        get("in_accel_z_raw")?,
    ];
    let matrix = read(path.join(format!("in_{kind}_mount_matrix")))
        .split([',', ';'])
        .map(|s| s.trim().parse::<f64>())
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    if matrix.len() != 9 || !scale.is_finite() || scale <= 0.
        || !matrix.iter().chain(raw.iter()).all(|n| n.is_finite()) {
        return None;
    }
    let axis = |i| (0..3).map(|j| raw[j] * matrix[i + j] * scale).sum::<f64>();
    let (x, y, z) = (axis(0usize), axis(3), axis(6));
    // Reject flat and diagonal poses. Compare the in-plane component with
    // total acceleration so a tilted stand still gives a stable direction.
    let planar = x.hypot(y);
    let magnitude = planar.hypot(z);
    if !(7.5..=12.).contains(&magnitude) || planar < 0.55 * magnitude
        || (x.abs() - y.abs()).abs() < 2.
    {
        return Some(-1);
    }
    // SSC publishes mounted chassis axes. The native landscape scanout
    // on Uke has its top edge on the negative Y side. Only auto uses this
    // conversion; explicit panel rotations are already in scanout space.
    Some(if x.abs() > y.abs() {
        if x > 0. { 3 } else { 1 }
    } else if y > 0. {
        2
    } else {
        0
    })
}
#[derive(Default)]
struct Orientation {
    pending: Option<std::thread::JoinHandle<Option<i32>>>,
    discard: bool,
    candidate: Option<(i32, Instant)>,
}
impl Orientation {
    fn reset(&mut self) {
        self.candidate = None;
        self.discard = self.pending.is_some();
        LAST_ANGLE.store(-2, std::sync::atomic::Ordering::Relaxed);
    }
    fn observe(&mut self, r: i32, now: Instant) -> i32 {
        if r < 0 {
            self.candidate = None;
            return r;
        }
        if let Some((last, since)) = self.candidate {
            if last == r {
                return if now.duration_since(since) >= Duration::from_millis(600) {
                    r
                } else {
                    -1
                };
            }
        }
        self.candidate = Some((r, now));
        -1
    }
    fn update(&mut self) -> i32 {
        // Direct IIO samples can block while SSC starts. Never stall PID 1.
        if self.pending.as_ref().is_some_and(|w| !w.is_finished()){return -1;}
        let previous=self.pending.take().and_then(|w|w.join().ok()).flatten()
            .filter(|_| !self.discard);
        self.discard = false;
        self.pending=std::thread::Builder::new().name("uke-rotation".into()).spawn(||{
            let mut paths=Vec::new();
            for entry in fs::read_dir("/sys/bus/iio/devices").ok()?.flatten(){
                let p=entry.path();
                match read(p.join("name")).as_str(){
                    "uke-ssc-accel"=>paths.insert(0,p),
                    "uke-ssc-gravity"=>paths.push(p),
                    _=>()
                }
            }
            paths.iter().find_map(|p|sample(p))
        }).ok();
        let r=previous.unwrap_or(-2);
        LAST_ANGLE.store(previous.unwrap_or(-2),std::sync::atomic::Ordering::Relaxed);
        self.observe(r,Instant::now())
    }
}
// e2fsck -n can exit zero after declining a metadata fix. Drain both streams
// without retaining file names or growing RAM in proportion to damage.
fn fs_findings(mut stream: impl std::io::Read) -> bool {
    let mut window = [0u8; 4112];
    let mut flagged = false;
    loop {
        match stream.read(&mut window[16..]) {
            Ok(0) => return flagged,
            Ok(n) => {
                let data = &window[..16 + n];
                flagged |= ["? no", "WARNING", "wrong", "skipping", "error"]
                    .iter()
                    .any(|word| {
                        data.windows(word.len())
                            .any(|v| v.eq_ignore_ascii_case(word.as_bytes()))
                    });
                window.copy_within(n..n + 16, 0);
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return true,
        }
    }
}
#[derive(Default)]
struct Backend {
    control: control::Port,
    startup_attempted: bool,
    counter_restored: bool,
    sensor_child: Option<sensors::Supervisor>,
    sensor_attempted: bool,
    usb_intent: Option<(i32, Instant)>,
    serial: Option<usb::Session>,
    terminal: Option<usb::tools::local::Terminal>,
    network_files: Option<fedora::Link>,
    network_owner: Option<(u32,u32)>,
    network_ready: bool,
    media_requested: bool,
    fs_job: Option<(std::process::Child, std::thread::JoinHandle<bool>)>,
    network_active: bool,
    guest_active:bool,
    provision_media: bool,
    provision_local: bool,
    repair_ready: bool,
    repair_active: bool,
    detached: Option<Instant>,
    layout_frozen: bool,
    link: Option<fedora::Link>,
    authorized: Option<fedora::Link>,
    file_user: Option<String>,
    resume_user: Option<(String, u32, u32)>,
    // Boot-local administrator identity. Never retain a password or USB grant.
    local_login: Option<(String,String,u32,u32)>,
    volume_space: Option<(u64,u64)>,
    file_rw: bool,
    file_usb: bool,
    file_media: partition::media::State,
    offline_child: Option<std::process::Child>,
    sharing: bool,
    users: Vec<CString>,
    limit: auth::Limit,
    orientation: Orientation,
    device: Option<String>,
    encrypted: Option<String>,
    touched: bool,
    disk_confirmed: bool,
    session: Option<usb::Session>,
    // FunctionFS has its own lifetime and event descriptors. The network
    // broker keeps both its control socket and its authenticated file link.
    adb: Option<usb::Session>,
    slot: i32,
}
impl Backend {
    fn shared_terminal_owner(&self) -> Option<(u32,u32)> {
        if !self.touched || self.guest_active || self.layout_frozen || self.provision_media
            || self.detached.is_some() || self.fs_job.is_some() || self.terminal.is_some() {
            return None;
        }
        if self.network_active && self.sharing && self.session.is_none() {
            let owner = self.network_owner?;
            if self.resume_user.as_ref().is_some_and(|(_,u,g)| (*u,*g)!=owner) {
                return None;
            }
            // Set only after local authentication or an authorized USB
            // administrator login. Never read the network control socket.
            return self.link.as_ref().map(|_|owner);
        }
        let (_,uid,gid)=self.resume_user.as_ref()?;
        (self.session.as_ref()?.adb_owner()==Some(*uid)).then_some((*uid,*gid))
    }
    fn standalone(&self)->bool{
        self.users.is_empty() && !self.layout_frozen && self.encrypted.is_none() &&
        self.detached.is_none() && !self.provision_media && !self.repair_active &&
        self.session.is_none() && std::process::id()==1 && repair::local_allowed() &&
        Path::new("/guest/usr/bin/uke-guest-shell").is_file()
    }
    fn planner_authorized(&self) -> bool {
        self.provision_media
            && self.touched
            && std::process::id() == 1
            && self
                .detached
                .is_some_and(|at| at.elapsed() < Duration::from_secs(180))
    }
    // A detached planner session cannot open files, a shell, or USB sharing.
    // Never rediscover the old filesystem after beginning the write phase.
    fn provision(&mut self, id: i32) -> i32 {
        let local = matches!(id, 67..=69);
        let id = if local { id - 5 } else { id };
        let profile = if local {
            repair::local_allowed()
        } else {
            Path::new("/etc/uke-provision.pem").is_file()
                && read("/proc/cmdline")
                    .split_ascii_whitespace()
                    .any(|w| w == "senemos.boot=provision-write-v1")
        };
        if std::process::id() != 1
            || self.sharing
            || !self.touched
            || self.session.is_some()
            || !profile
            || (self.provision_media && self.provision_local != local)
        {
            return 4;
        }
        if id == 64 {
            if !self.planner_authorized() || self.layout_frozen {
                return 4;
            }
            self.layout_frozen = true;
            return 0;
        }
        if self.layout_frozen {
            return 4;
        }
        if self.planner_authorized() {
            return 0;
        }
        if !self.authenticated() {
            return 4;
        }
        if id == 62 {
            if self.provision_media {
                return 0;
            }
            let Some(dev) = reset::media() else {
                return 4;
            };
            if local {
                if self.device.is_none()
                    || self.device != partition()
                    || !repair::external_device(&dev)
                    || !self.device.as_deref().is_some_and(repair::correct_root)
                {
                    return 4;
                }
                self.provision_media = mount_fs(&dev, "/run/uke-provision", "ext4", 14, "");
                self.provision_local = self.provision_media;
                return if self.provision_media { 0 } else { 4 };
            }
            self.provision_media = ["exfat", "vfat", "ext4"].iter().any(|kind| {
                mount_fs(
                    &dev,
                    "/run/uke-provision",
                    kind,
                    15,
                    if *kind == "ext4" { "noload" } else { "" },
                )
            });
            return if self.provision_media { 0 } else { 4 };
        }
        if !self.provision_media
            || !self.device.as_deref().is_some_and(repair::correct_root)
            || partition() != self.device
        {
            return 4;
        }
        self.close_files();
        if unsafe { umount(c"/system".as_ptr()) } != 0 {
            return 4;
        }
        self.device = None;
        self.users.clear();
        self.detached = Some(Instant::now());
        0
    }
    fn logout(&mut self) {
        self.adb = None;
        self.usb_intent = None;
        self.resume_user = None;
        self.repair_ready = false;
        self.network_ready = false;
        self.media_requested = false;
        repair::finish(self);
        self.detached = None;
        if self.provision_media && unsafe { umount(c"/run/uke-provision".as_ptr()) } == 0 {
            self.provision_media = false;
            self.provision_local = false;
        }
        self.close_files();
    }
    fn close_files(&mut self) {
        self.file_media.reset_selection();
        self.authorized = None;
        if let Some(mut child) = self.offline_child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        self.file_user = None;
        files::release(self);
    }
    fn preferences_session(&mut self)->bool {
        if !self.network_active{return self.authenticated();}
        !self.guest_active && self.touched && self.resume_user.as_ref().is_some_and(|(_,uid,gid)|
            self.network_owner==Some((*uid,*gid))) &&
            self.network_files.as_ref().is_some_and(|link|files::alive(&link.0))
    }
    fn authenticated(&mut self) -> bool {
        // A status query during a fresh repair login must not discard its challenge.
        if self.sharing || self.session.is_some() || self.repair_ready || self.network_ready || self.usb_intent.is_some() {
            return false;
        }
        if self.authorized.as_ref().is_some_and(|l| files::alive(&l.0)) {
            true
        } else {
            self.logout();
            false
        }
    }
    fn fs_start(&mut self, repairing: bool) -> i32 {
        if std::process::id() != 1
            || !self.touched
            || self.sharing
            || self.session.is_some()
            || !repair::local_allowed()
            || self.file_user.is_none()
            || !self.authenticated()
            || files::mode(self, false) != 0
        {
            return 9;
        }
        let Some(device) = self.device.clone() else {
            return 4;
        };
        if self.device != partition()
            || !repair::correct_root(&device)
            || volume::btrfs(&device)
            || self.provision_media
            || (repairing
                && (battery() < 40
                    || read("/sys/class/power_supply/qcom-battmgr-bat/health") != "Good"))
        {
            return 4;
        }
        self.logout();
        if self.layout_frozen || unsafe { umount(c"/system".as_ptr()) } != 0 {
            return 4;
        }
        self.device = None;
        self.users.clear();
        let devnum = read(format!(
            "/sys/class/block/{}/dev",
            device.trim_start_matches("/dev/")
        ));
        let table = read("/proc/self/mountinfo");
        if partition().as_ref() == Some(&device)
            && !devnum.is_empty()
            && !table.is_empty()
            && !table
                .lines()
                .any(|l| l.split_whitespace().nth(2) == Some(&devnum))
        {
            use std::process::Stdio;
            if let Ok((reader, writer)) = std::io::pipe() {
                if let Ok(copy) = writer.try_clone() {
                    if let Ok(child) = Command::new("/bin/e2fsck")
                        .env_clear()
                        .env("LC_ALL", "C")
                        .args(["-f", if repairing { "-p" } else { "-n" }, &device])
                        .stdin(Stdio::null())
                        .stdout(writer)
                        .stderr(copy)
                        .spawn()
                    {
                        self.fs_job =
                            Some((child, std::thread::spawn(move || fs_findings(reader))));
                    }
                }
            }
        }
        if self.fs_job.is_none() {
            self.discover();
            return 4;
        }
        0
    }
    fn fs_poll(&mut self) -> i32 {
        let Some((child, _)) = self.fs_job.as_mut() else {
            return 6;
        };
        let code = match child.try_wait() {
            Ok(None) => return 2,
            Ok(Some(exit)) => exit.code(),
            Err(_) => return 2,
        };
        let flagged = self.fs_job.take().unwrap().1.join().unwrap_or(true);
        self.discover();
        match code {
            Some(0) if flagged => 5,
            Some(0) => 3,
            Some(1) => 4,
            Some(4) => 5,
            _ => 6,
        }
    }
    fn discover(&mut self) {
        if self.fs_job.is_some() {
            return;
        }
        if self.layout_frozen
            || self.repair_active
            || self.detached.is_some()
            || self.session.is_some()
            || !self.users.is_empty()
        {
            return;
        }
        if self.device.is_none() && self.encrypted.is_none() {
            if let Some(p) = partition() {
                if encrypted::luks(&p) {
                    self.encrypted = Some(p)
                } else if installed(&p) {
                    self.device = Some(p)
                }
            }
        }
        if self.device.is_some() && !self.startup_attempted {
            self.startup_attempted = true;
            adsp::start(Path::new(ROOT));
            if !date_ready() {
                let ok = counter::restore(Path::new(ROOT)).is_some();
                self.counter_restored = ok;
                recovery_log::note(&format!("PMIC counter time restored={ok}"));
            }
        }
        if self.device.is_some() && date_ready() {
            self.users = auth::admins(Path::new(ROOT), None)
                .unwrap_or_default()
                .into_iter()
                .filter_map(|s| CString::new(s).ok())
                .collect();
        }
    }
    fn restore_login(&mut self, name: String, uid: u32, gid: u32) -> i32 {
        self.discover();
        if !self.touched || self.layout_frozen || self.device != partition()
            || self.device.is_none() || self.sharing || self.session.is_some()
            || !self.users.iter().any(|n| n.as_bytes() == name.as_bytes())
            || !fedora::account_at(&name, Path::new(ROOT))
                .is_ok_and(|id| id.uid == uid && id.gid == gid)
        {
            return 9;
        }
        files::offline(self, &name, false)
    }
    fn close(&mut self) {
        if let Some(s) = self.session.take() {
            drop(s);
            self.discover()
        }
    }
}
#[no_mangle]
extern "C" fn admin(b: &Backend, index: usize) -> *const c_char {
    b.users.get(index).map_or(std::ptr::null(), |s| s.as_ptr())
}
#[no_mangle]
extern "C" fn status(b: &mut Backend, i: i32) -> i32 {
    if i==0 {if let Some(proc)=b.sensor_child.as_mut(){
        if let Ok(Some(code))=proc.try_wait(){
            recovery_log::note(&format!("SSC supervisor exit={:?}",code.code()));b.sensor_child=None;
        }
    }}
    if i == 14 {
        return b.fs_poll();
    }
    if i == 13 {
        return i32::from(b.planner_authorized());
    }
    if i == 12 {
        return i32::from(b.authenticated());
    }
    match i {
        0 => {
            b.discover();
            if b.device.is_none() || b.layout_frozen || b.guest_active {
                b.volume_space=None;
            } else if !b.repair_active && !b.network_active && b.detached.is_none() {
                let (total,free)=unsafe{(storage(0),storage(1))};
                b.volume_space=(total>0 && free<=total).then_some((total,free));
            }
            battery()
        }
        1 => b.slot,
        15 if b.encrypted.is_some() => 10,
        15 if b.device.is_none() => 11,
        15 if !date_ready() => 12,
        15 if b.users.is_empty() => 13,
        15 => 4,
        16 => governor::mode(),
        17 => b.serial.as_ref().map_or(-1,usb::Session::fd),
        18 => b.serial.as_ref().map_or(-1,usb::Session::ipc),
        19 => {
            if b.serial.as_mut().is_some_and(|s|!s.connected()){
                b.serial=None;
                recovery_log::note("USB serial disconnected");
            }
            i32::from(b.serial.is_some())
        }
        24 => control::fd(b),
        29 => i32::from(b.counter_restored && date_ready()),
        31 => i32::from(mobile_account::pending(b)),
        32 => i32::from(b.sensor_child.is_some()),
        33 => i32::from(b.local_login.is_some() && !b.layout_frozen),
        35 => b.terminal.as_ref().map_or(-1,|t| t.link.fd()),
        36 => b.adb.as_ref().map_or(-1,usb::Session::fd),
        37 => b.adb.as_ref().map_or(-1,usb::Session::ipc),
        34 => {
            if b.network_active && !b.guest_active && !b.layout_frozen {
                if let Some(space)=b.network_files.as_mut().and_then(files::volume_space) {
                    b.volume_space=Some(space);
                }
            }
            0
        }
        30 => i32::from(b.device.is_some() && !b.network_active && wifi::history().is_some()),
        28 => i32::from(b.serial.as_ref().is_some_and(usb::Session::pending)
            || b.adb.as_ref().is_some_and(usb::Session::pending)
            || b.session.as_ref().is_some_and(usb::Session::pending)),
        20 => i32::from(b.network_active),
        23 => i32::from(b.network_active && b.network_files.is_some() && !b.guest_active),
        21=>i32::from(b.guest_active||b.standalone()),
        22=>i32::from(!usb::qualified()),
        2 | 3 if b.device.is_some() => {
            let (all,free)=b.volume_space.unwrap_or_default();
            let bytes=if i==2 { all.saturating_sub(free) } else { all };
            (bytes / 1_000_000_000) as i32
        },
        4 => b.limit.wait(Instant::now()) as i32,
        5 => b.orientation.update(),
        6 => i32::from(b.adb.as_mut().or(b.session.as_mut()).is_some_and(|s| s.connected())),
        7 => i32::from(!b.provision_media && !b.repair_active && reset::scan()),
        11 => i32::from(b.encrypted.is_some()),
        8 if b.sharing => b.link.as_ref().map_or(-1, fedora::Link::fd),
        8 => b.session.as_ref().map_or(-1, usb::Session::fd),
        9 => -1,
        _ => 0,
    }
}
#[no_mangle]
extern "C" fn action(b: &mut Backend, id: i32, user: *const c_char, pass: *const c_char) -> i32 {
    if id==109 || id==53 || id==8 {
        if b.terminal.take().is_some() {recovery_log::note("RAM terminal closed");}
        if id==109 {return 0;}
    }
    if id==56 && user.is_null() && pass.is_null() && (b.network_active || b.session.is_some()) {
        let Some((uid,gid))=b.shared_terminal_owner() else {return 9;};
        return usb::tools::local::open(b,uid,gid);
    }
    if id==108 {
        if std::process::id()!=1 || !b.touched || b.layout_frozen || b.repair_active ||
            b.sharing || b.guest_active || b.provision_media || b.detached.is_some() ||
            b.session.is_some() || b.fs_job.is_some() {return 9;}
        let Some((dev,name,uid,gid))=b.local_login.clone() else {return 9};
        if b.device.as_ref()!=Some(&dev) || partition().as_ref()!=Some(&dev)
            || !auth::admins(Path::new(ROOT),None).is_some_and(|a|a.contains(&name))
            || b.restore_login(name,uid,gid)!=0 {
            b.local_login=None;
            return 9;
        }
        return 0;
    }
    if id==107 {
        if !b.touched || user.is_null() || pass.is_null() {return 13}
        let Ok(name) = unsafe { CStr::from_ptr(user) }.to_str() else {return 13};
        return mobile_account::enroll(b,name,unsafe { CStr::from_ptr(pass) });
    }
    if matches!(id,103|104) {
        if std::process::id()!=1 || b.sharing || b.network_active || b.repair_active || b.fs_job.is_some() || b.provision_media || b.layout_frozen {return 9}
        let Some(uid)=usb::owner(b) else{return 13};
        b.touched=true;
        if b.standalone(){return if id==103 {repair::guest(b)} else {9}}
        let Some(user)=b.users.iter().filter_map(|s|s.to_str().ok()).find(|name|fedora::account_at(name,Path::new(ROOT)).is_ok_and(|id|id.uid==uid)).map(str::to_owned) else{return 13};
        let local=b.file_user.as_deref()==Some(user.as_str()) && b.authenticated();
        if b.file_usb || (b.file_rw && (!local || files::mode(b,false)!=0)) {return 16}
        b.media_requested=true;
        let rc=repair::start_mode(b,Some(&user),id==104);
        if local && rc==0 {
            if let Some((owner,gid))=b.network_owner.filter(|p|p.0==uid) {
                b.resume_user=Some((user,owner,gid));
            }
        }
        return rc;
    }
    if id==102 {
        let Some(link)=b.network_files.as_mut() else {return 4};
        let mut ready=[1];
        if std::io::Read::read_exact(&mut link.0,&mut ready).is_ok() && ready==[0] {return 0;}
        b.network_files=None;
        return 4
    }
    if id==95 { b.serial=None; return 0; }
    if id==111 { b.adb=None; return 0; }
    if b.fs_job.is_some() {
        return 4;
    }
    if matches!(id, 75 | 76) {
        return b.fs_start(id == 76);
    }
    if matches!(id, 62..=64 | 67..=69) {
        return b.provision(id);
    }
    if (b.detached.is_some() || b.layout_frozen) && !matches!(id, 8 | 50 | 51 | 53) {
        return 4;
    }
    if (89..=94).contains(&id) && b.network_active {
        let result = ["empty","results","no-interface","unmanaged","unavailable","request-failed"][(id-89) as usize];
        recovery_log::note(&format!("Wi-Fi scan={result}"));
        return 0;
    }
    if b.network_active && matches!(id,12|59|81|83|84) && user.is_null() && pass.is_null() {
        return usb::parallel_usb(b,id);
    }
    if id==110 {
        // Use the existing files-only broker when Wi-Fi is off. A subsequent
        // Wi-Fi request promotes that broker without remounting the volume.
        if !b.touched || std::process::id()!=1 || b.serial.is_some() || b.adb.is_some()
            || b.session.is_some() || b.provision_media || b.guest_active {return 9;}
        if b.network_active {return usb::parallel_usb(b,80)}
        if !b.authenticated() || b.file_usb || files::mode(b,false)!=0 {return 9;}
        let Some(name)=b.file_user.clone() else{return 9};
        let Ok(who)=fedora::account_at(&name,Path::new(ROOT)) else{return 9};
        let rc=repair::start_mode(b,Some(&name),true);
        if rc==0 {b.resume_user=Some((name,who.uid,who.gid));}
        return rc;
    }
    if matches!(id,96|99|100|101){
        if !b.touched||std::process::id()!=1||!repair::local_allowed()||b.adb.is_some()||
            b.session.is_some()||b.provision_media||((b.sharing||b.repair_active)&&!b.network_active){return 9;}
        if id==101{return if usb::clear_upload(b).is_ok(){0}else{4}}
        if id!=100{return if usb::receive(b,id==96).is_ok(){0}else{4}}
        if b.serial.is_some()||b.terminal.is_some()||b.sharing||b.repair_active||b.network_active||b.file_rw||b.file_usb{return 9;}
        if pass.is_null()||unsafe{CStr::from_ptr(pass)}.to_bytes()!=b"ERASE USERDATA"||b.encrypted.is_some()||!matches!(b.slot,1|2){return 9;}
        // A malformed policy, missing clock or disabled login is never an
        // account-free installation. Never unlock or mount encrypted storage.
        let empty=b.standalone()&&(b.device.is_none()||
            (auth::admins(Path::new(ROOT),None).is_some_and(|list|list.is_empty())&&
             std::fs::read_to_string("/system/etc/passwd").is_ok_and(|s|s.lines().all(|l|l.split(':').nth(2).and_then(|x|x.parse::<u32>().ok()).is_some_and(|id|id<1000||id==65534)))));
        if !empty && !b.authenticated(){return 9;}
        b.logout();
        if let Some(dev)=b.device.as_deref(){
            if !repair::correct_root(dev)||unsafe{umount(c"/system".as_ptr())}!=0{return 4;}
        }
        b.layout_frozen=true;
        b.device=None;b.users.clear();
        recovery_log::note("Fastboot ZIP erase confirmation accepted locally");
        return 0;
    }
    if id==97 && b.touched && b.standalone(){return repair::guest(b)}
    // One touchscreen consent, consumed immediately. No stored password and
    // no reusable USB permission when returning to an already unlocked menu.
    if matches!(id,105|106) {
        if !b.touched || b.serial.is_some() || b.provision_media || !b.authenticated()
            || b.device.is_none() || b.device!=partition() || files::mode(b,false)!=0 {return 9;}
        let Some(name)=b.file_user.clone() else{return 9};
        let Ok(who)=fedora::account_at(&name,Path::new(ROOT)) else{return 9};
        let mode=if id==105 {80} else {82};
        b.usb_intent=Some((mode,Instant::now()));
        let rc=usb::open(b,mode,&name);
        if mode==80 {
            if rc==0 {b.resume_user=Some((name,who.uid,who.gid));}
            else if b.file_user.is_none() {let _=b.restore_login(name,who.uid,who.gid);}
        }
        return rc;
    }
    if id==88 && b.touched && b.standalone(){return usb::background(b,1000,1000)}
    if id==88 && b.serial.is_none() && b.network_active && b.touched && b.sharing && b.session.is_none() {
        // A private network session already holds a fresh local administrator login.
        let Some((uid,gid))=b.network_owner else{return 9};
        return usb::background(b,uid,gid);
    }
    if b.serial.is_some() && matches!(id,12|13|59|80..=84|87|88) {return 8;}
    if matches!(id, 87 | 88) {
        b.usb_intent = None;
        if !b.touched || b.session.is_some() || b.sharing || b.provision_media || b.repair_active {
            return 9;
        }
        if b.device.is_none() || b.users.is_empty() {
            return status(b, 15);
        }
        b.usb_intent = Some((if id == 87 { 80 } else { 82 }, Instant::now()));
        return 0;
    }
    if matches!(id, 80 | 82) && (user.is_null() || pass.is_null() || !b.touched) {
        return 9;
    }
    if matches!(id, 85 | 86) {
        return if !b.touched { 9 } else if governor::set((id - 85) as usize) { 0 } else { 14 };
    }
    if id == 53 {
        b.sharing = false;
        b.link = None;
        b.logout();
        b.touched = false;
        b.close();
    }
    if id == 77 {
        // Return from an explicitly closed tool. Only a still-unlocked local
        // login can create a return ticket and locking destroys it.
        let Some((name, uid, gid)) = b.resume_user.take() else {
            return 9;
        };
        if !b.touched || !(b.sharing || b.session.is_some()) {
            return 9;
        }
        b.sharing = false;
        b.link = None;
        b.logout();
        b.close();
        return b.restore_login(name,uid,gid);
    }
    if id == 74 {
        if !b.touched || b.sharing || b.session.is_some() {
            return 9;
        }
        b.media_requested = true;
        return 0;
    }
    if matches!(id, 12 | 13 | 56 | 59 | 60 | 66 | 70 | 80..=84)
        && user.is_null()
        && pass.is_null()
        && b.touched
        && !b.sharing
        && b.session.is_none()
        && b.file_user.is_some()
        && b.authenticated()
    {
        if id == 13 && !b.disk_confirmed {
            return 2;
        }
        b.disk_confirmed = false;
        let name = b.file_user.clone().unwrap();
        let Ok(who) = fedora::account_at(&name, Path::new(ROOT)) else {
            return 4;
        };
        if id==56 {
            if b.device.is_none() || b.device!=partition() {return 9;}
            return usb::tools::local::open(b,who.uid,who.gid);
        }
        if files::mode(b, false) != 0 {
            return 4;
        }
        let result = match id {
            60 => {
                b.logout();
                files::offline(b, &name, true)
            }
            66 | 70 => repair::start(b, (id == 70).then_some(&name)),
            _ => usb::open(b, id, &name),
        };
        if result == 0 && id != 13 {
            b.resume_user = Some((name, who.uid, who.gid));
        }
        return result;
    }
    if id == 70 && (!b.network_ready || !b.touched) {
        return 9;
    }
    if !matches!(id, 50 | 51 | 70) {
        b.network_ready = false;
    }
    if id == 66 && (!b.repair_ready || !b.touched) {
        return 9;
    }
    if !matches!(id, 50 | 51 | 66) {
        b.repair_ready = false;
    }
    if matches!(id, 56 | 58 | 60 | 65 | 71) && !b.touched {
        return 9;
    }
    if id==8 {
        b.serial=None;
        if b.network_active { b.sharing=false; b.link=None; b.logout(); }
    }
    if b.sharing && !matches!(id, 50 | 51 | 53) {
        return 4;
    }
    if matches!(id, 72 | 73) {
        return files::mode(b, id == 72);
    }
    if matches!(id, 65 | 71) {
        if b.session.is_some()
            || b.device.is_none()
            || b.device != partition()
            || b.users.is_empty()
        {
            return 4;
        }
        b.logout();
        b.repair_ready = id == 65;
        b.network_ready = id == 71;
        return 0;
    }
    if matches!(id, 54 | 55) {
        return if !b.touched {
            9
        } else if b.device.is_none() || b.users.is_empty() {
            4
        } else {
            0
        };
    }
    if id == 57 {
        let Some(dev) = b.encrypted.as_deref() else {
            return 4;
        };
        if pass.is_null()
            || !b.limit.attempt(Instant::now(), || {
                encrypted::open(dev, unsafe { CStr::from_ptr(pass) }.to_bytes())
            })
        {
            return 1;
        }
        b.encrypted = None;
        b.device = Some(encrypted::mapping());
        b.discover();
        return 0;
    }
    if id == 52 || id == 53 {
        b.disk_confirmed = id == 52;
        return 0;
    }
    if id == 51 {
        b.orientation.reset();
        return 0;
    }
    if id == 50 {
        b.touched = true;
        return 0;
    }
    if b.session.is_some() {
        b.close();
        return 4;
    }
    if id == 13 && !b.disk_confirmed {
        return 2;
    }
    if id != 13 {
        b.disk_confirmed = false;
    }
    match id {
        12 | 13 | 56 | 58 | 59 | 60 | 66 | 70 | 80..=84 => {
            if user.is_null() || pass.is_null() || b.device.is_none() {
                return 1;
            }
            let login = unsafe { CStr::from_ptr(user) }
                .to_str()
                .unwrap_or_default()
                .to_owned();
            let name = login.as_str();
            let key = unsafe { CStr::from_ptr(pass) };
            if !b.limit.attempt(Instant::now(), || {
                auth::admins(Path::new(ROOT), Some((name, key))).is_some_and(|v| v.len() == 1)
            }) {
                return 1;
            }
            if b.touched {
                recovery_log::note("local administrator authenticated via touchscreen");
                if !b.sensor_attempted && b.device.is_some(){
                    b.sensor_attempted=true;
                    b.sensor_child=sensors::begin().ok();
                    recovery_log::note(&format!("SSC supervisor started={}",b.sensor_child.is_some()));
                }
                hardware_status();
            }
            b.disk_confirmed = false;
            if matches!(id, 66 | 70) {
                b.repair_ready = false;
                let rc=repair::start(b, (id == 70).then_some(name));
                if id==70 && rc==0 {
                    if let Some((uid,gid))=b.network_owner {
                        b.resume_user=Some((login,uid,gid));
                    }
                }
                return rc;
            }
            if id == 56 {
                if b.device!=partition() {return 9;}
                let Ok(who)=fedora::account_at(name,Path::new(ROOT)) else {return 4;};
                return usb::tools::local::open(b,who.uid,who.gid);
            }
            if matches!(id, 58 | 60) {
                b.logout();
                let rc=files::offline(b, name, id == 60);
                if rc==0 && id==58 && b.touched && std::process::id()==1 {
                    if let (Some(dev),Ok(who))=(b.device.clone(),fedora::account_at(name,Path::new(ROOT))) {
                        b.local_login=Some((dev,name.to_string(),who.uid,who.gid));
                    }
                }
                return rc;
            }
            usb::open(b, id, name)
        }
        14 | 15 => {
            if b.device.as_deref().is_some_and(volume::btrfs) {
                return 4;
            }
            if reset::prepare(id == 14, battery()) {
                5
            } else {
                3
            }
        }
        8..=11 => {
            if id != 8 && !select_boot(id, b.slot) {
                return 4;
            }
            recovery_log::note(&format!("restart requested from the menu, choice {id}"));
            recovery_log::flush("restart from menu");
            unsafe {
                sync();
                reboot(0x01234567);
            }
            4
        }
        _ => 4,
    }
}
fn select_boot(id: i32, current: i32) -> bool {
    // Pass a target only to the trusted offline deployment adapter. Running
    // Fedora’s updater here would misidentify this independent kernel.
    let target = match id {
        9 => "a",
        10 => "b",
        11 => "rescue",
        _ => return false,
    };
    if current == 0 || !Path::new("/bin/uke-recovery-boot").is_file() {
        return false;
    }
    ["check", "select", "verify"]
        .iter()
        .all(|op| run("/bin/uke-recovery-boot", &[op, target]))
}
fn preview(n: i32, font: &CStr) -> i32 {
    unsafe { display(std::ptr::null_mut(), font.as_ptr(), n) }
}
// No udev runs in this root. The DPU component master also waits for DP,
// whose PHY bridge in turn needs the PMIC connector and its Type-C mux.
const DISPLAY_CHAIN: [&str; 12] = [
    "qrtr",
    "i2c-qcom-geni", "wcd939x-uke-typec", "phy-qcom-qmp-combo",
    "pmic_glink", "aux-hpd-bridge", "pmic_glink_altmode", "aux-bridge",
    "dispcc-sm8550", "ktz8866", "panel-xiaomi-o82", "msm",
];
// The first display-specific module. UFS and I2C are already up by then.
const EARLY_FLUSH_BEFORE: [&str; 1] = ["dispcc-sm8550"];
// Longer than the module set and the 15 s panel search together.
const WATCHDOG_SECONDS: u64 = 90;
fn has_display_chain(modules: &str) -> bool {
    let pos = |name: &str| modules.lines().position(|v| v == name);
    if !matches!((pos("qrtr"), pos("pmic_glink")), (Some(q), Some(p)) if q < p) {
        return false;
    }
    DISPLAY_CHAIN.iter().all(|&name| modules.lines().any(|m| m == name))
}
fn on_panel_failure(rc: i32, restart: impl FnOnce()) {
    // display() returns 1 exclusively when Panel::init fails, before run().
    if rc == 1 {
        restart();
    }
}
#[no_mangle]
extern "C" fn recovery_log_ready() {
    recovery_log::ready();
}
fn hardware_status() {
    let running = |name: &str| fs::read_dir("/sys/class/remoteproc").is_ok_and(|d| {
        d.flatten().any(|e| read(e.path().join("name")) == name
            && read(e.path().join("state")) == "running")
    });
    recovery_log::note(&format!(
        "adsp={} wpss={} battery={}% usb_online={} udc={} cpu_mode={}",
        running("adsp"), running("wpss"), battery(),
        read("/sys/class/power_supply/qcom-battmgr-usb/online"),
        fs::read_dir("/sys/class/udc").is_ok_and(|mut d| d.next().is_some()), governor::mode()
    ));
}
fn boot_note(note: &str) {
    use std::io::Write;
    // Live kernel log only. The persistent record is Recovery's own log.
    if let Ok(mut f) = fs::OpenOptions::new().write(true).open("/dev/kmsg") {
        let _ = writeln!(f, "Uke Recovery {VERSION}: {note}");
    }
    recovery_log::note(note);
}
// An early return must not strand PID 1 before the first-frame watchdog.
// Only the two supported board compatibles can take this path. Never
// mount a data volume, start services or infer an SKU on an identity error.
fn board_matches(compat: &str) -> bool {
    ["xiaomi,uke", "qcom,sm7675"]
        .iter().all(|expected| compat.split('\0').any(|c| c == *expected))
}
fn supported_model(model: &str) -> bool {
    matches!(model, "POCO Pad X1" | "Xiaomi Pad 7")
}
fn boot_summary(get: impl Fn(&str) -> String) -> String {
    let number = |k| get(k).parse::<i32>().unwrap_or(-1);
    format!("identity={} selected={} raw={} nodes={} gap={} tail={} error={}",
        number("identity_valid"), number("recovery_selected"), number("bootconfig_raw_size"),
        number("bootconfig_nodes"), number("bootconfig_gap_offset"),
        number("bootconfig_tail_bytes"), number("bootconfig_error_offset"))
}
fn handoff_summary() -> String {
    boot_summary(|k| read(Path::new("/sys/firmware/uke").join(k)))
}
fn report_boot_failure(reason: &'static str) -> bool {
    use std::io::Write;
    // PMSG is volatile and optional. Never print boot arguments or read
    // identifiers, and never create a file when a device node is absent.
    let message = format!("Uke Recovery {VERSION} {reason} {}\n", handoff_summary());
    let mut visible = false;
    for path in ["/dev/kmsg", "/dev/pmsg0", "/dev/tty0", "/dev/console"] {
        if fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_char_device()) {
            if let Ok(mut f) = fs::OpenOptions::new().write(true).open(path) {
                if f.write_all(message.as_bytes()).is_ok() && path == "/dev/tty0" {
                    visible = true;
                }
            }
        }
    }
    visible
}
fn abort_start(reason: &'static str) -> ! {
    if recovery_log::bounded_diagnostic(Duration::from_secs(2), move || {
        report_boot_failure(reason)
    }) == Some(true) {
        // Give the operator time to read the reason. A cold reset may
        // discard both the pmsg record and the console ring.
        std::thread::sleep(Duration::from_secs(8));
    }
    loop {
        unsafe { reboot(0x01234567); }
        std::thread::sleep(Duration::from_secs(10));
    }
}
fn boot() {
    let dev = mount_fs("devtmpfs", "/dev", "devtmpfs", 2, "mode=0755");
    let proc_ok = mount_fs("proc", "/proc", "proc", 14, "");
    let sys = mount_fs("sysfs", "/sys", "sysfs", 14, "");
    let compat = if proc_ok { read("/proc/device-tree/compatible") }
        else { read("/sys/firmware/devicetree/base/compatible") };
    let board = board_matches(&compat);
    if !dev || !proc_ok || !sys {
        if board { abort_start("E_BOOT_MOUNT"); }
        return;
    }
    unsafe {
        prctl(4, 0usize, 0usize, 0usize, 0usize);
    }
    if !board || !supported_model(&read("/proc/device-tree/model")) {
        if board { abort_start("E_BOOT_IDENTITY"); }
        if compat.contains("linux,dummy-virt") && preview(99, c"/font.ttf") == 0 {
            if !has_display_chain(&read("/modules"))
                || !Path::new("/lib/firmware/qca6750/wpss.mdt").is_file()
                || !read("/network-modules")
                    .lines()
                    .eq(["qrtr-smd", "qcom_q6v5_pas", "ath11k_ahb"])
                || !format!("{}\n{}", read("/modules"), read("/network-modules"))
                    .lines()
                    .all(|name| run("/bin/modprobe", &["--dry-run", name]))
                || !run("/bin/e2fsck", &["-V"])
                || !run("/bin/openssl", &["version"])
                || !run("/bin/rsync", &["--version"])
                || !run("/bin/cryptsetup", &["--version"])
                || usb::qualified()
            {
                println!("FAIL initramfs dependency checks");
                unsafe {
                    reboot(0x4321fedc);
                }
                return;
            }
            println!(
                "PASS Uke Recovery {VERSION} ARM64 init, layout, rotation, navigation and keyboard"
            );
            unsafe {
                reboot(0x4321fedc);
            }
        }
        return;
    }
    // Arm before configfs, pstore and the first battery or boot-id read.
    if !recovery_log::watchdog(Duration::from_secs(WATCHDOG_SECONDS)) {
        abort_start("E_BOOT_WATCHDOG");
    }
    recovery_log::stage("initializing recovery log");
    mount_fs("configfs", "/sys/kernel/config", "configfs", 14, "");
    mount_fs("pstore", "/sys/fs/pstore", "pstore", 15, "");
    let boot_id = read("/proc/sys/kernel/random/boot_id");
    recovery_log::begin(format!(
        "Uke Recovery {VERSION} kernel={} slot={} boot={} battery={}%",
        read("/proc/sys/kernel/osrelease"),
        match observed(&read("/proc/cmdline"), &read("/proc/bootconfig")) {
            1 => "a",
            2 => "b",
            _ => "unknown",
        },
        boot_id.get(..8).unwrap_or("unknown"),
        battery()
    ));
    boot_note(&format!("handoff: {}", handoff_summary()));
    let modules_started = Instant::now();
    let (mut loaded, mut failed, mut early) = (0, 0, false);
    for name in read("/modules").lines() {
        // Keep the signed ZRAM dependency set available for local, explicit activation only.
        if name == "zram" { continue; }
        // Record the boot before the display stack loads, so a hang there
        // still leaves the earlier steps on persist.
        if !early && EARLY_FLUSH_BEFORE.contains(&name) {
            early = true;
            recovery_log::stage("waiting for persist");
            recovery_log::wait_for_persist(3000);
            recovery_log::note(&format!("modules: {loaded} loaded, {failed} failed before display"));
            recovery_log::flush("before display modules");
        }
        recovery_log::stage(&format!("loading module {name}"));
        let started = Instant::now();
        let ok = run("/bin/modprobe", &[name]);
        let ms = started.elapsed().as_millis();
        if ok {
            loaded += 1;
            if ms >= 500 {
                recovery_log::note(&format!("module {name} slow: {ms} ms"));
            }
        } else {
            failed += 1;
            if DISPLAY_CHAIN.contains(&name) {
                boot_note(&format!("display module failed: {name}"));
            } else {
                recovery_log::note(&format!("module {name} failed"));
            }
        }
    }
    recovery_log::note(&format!(
        "modules: {loaded} loaded, {failed} failed in {} ms",
        modules_started.elapsed().as_millis()
    ));
    // Separates a stop while the display modules load from a panel failure.
    if !early {
        recovery_log::stage("waiting for persist");
        recovery_log::wait_for_persist(3000);
    }
    for name in ["qrtr", "pmic_glink", "aux_bridge", "msm"] {
        recovery_log::note(&format!("module {name} present={}", Path::new("/sys/module").join(name).is_dir()));
    }
    recovery_log::flush("modules loaded");
    recovery_log::stage("checking signed runtime");
    if let Err(error) = runtime_boot::activate() {
        boot_note(&format!("using embedded recovery: {error}"));
    }
    start_interface();
}
fn start_interface() {
    if !date_ready() {
        run("/bin/hwclock", &["--hctosys", "--utc", "--noadjfile"]);
    }
    let mut backend = Backend {
        slot: observed(&read("/proc/cmdline"), &read("/proc/bootconfig")),
        ..Default::default()
    };
    recovery_log::stage("finding installations");
    backend.discover();
    recovery_log::note(&format!("partition={} mounted={} locked={} clock={} eligible_admin={} usb_qualified={}",
        partition().is_some(), backend.device.is_some(), backend.encrypted.is_some(), date_ready(),
        !backend.users.is_empty(), usb::qualified()));
    hardware_status();
    recovery_log::stage("starting the display");
    let rc = unsafe {
        display(
            (&mut backend as *mut Backend).cast(),
            c"/font.ttf".as_ptr(),
            -1,
        )
    };
    hardware_status();
    backend.serial=None;
    backend.logout();
    if rc != 1 {
        recovery_log::note(&format!("interface ended, rc={rc}"));
        recovery_log::flush("interface ended");
    }
    on_panel_failure(rc, || {
        boot_note("panel initialization failed before first frame, requesting normal boot");
        let trace = unsafe { CStr::from_ptr(panel_trace()) }.to_string_lossy().into_owned();
        for line in trace.lines() {
            recovery_log::note(&format!("panel: {line}"));
        }
        recovery_log::display_failure();
        recovery_log::flush("panel failure, restarting to Fedora");
        unsafe {
            sync();
            reboot(0x01234567);
        }
    });
}
fn main() {
    if std::process::id() == 1 {
        if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("--runtime-v1"))
            && Path::new("/.uke-runtime/activated").is_file()
            && board_matches(&read("/proc/device-tree/compatible"))
            && supported_model(&read("/proc/device-tree/model"))
        {
            unsafe { prctl(4, 0usize, 0usize, 0usize, 0usize); }
            if !recovery_log::watchdog(Duration::from_secs(WATCHDOG_SECONDS)) {
                abort_start("E_BOOT_WATCHDOG");
            }
            recovery_log::begin(format!("Uke Recovery {VERSION} signed runtime kernel={} base={} slot={} battery={}%",
                read("/proc/sys/kernel/osrelease"), read("/.uke-runtime-base"),
                observed(&read("/proc/cmdline"), &read("/proc/bootconfig")), battery()));
            start_interface();
        } else {
            boot();
        }
        loop {
            std::thread::park()
        }
    }
    let args: Vec<_> = std::env::args().collect();
    if args.first().is_some_and(|s|s.rsplit('/').next()==Some("ukerec")){
        if let Err(e)=control::cli(args[1..].to_vec()){eprintln!("ukerec: {e}"); std::process::exit(1)}
        return
    }
    if args.first().is_some_and(|s|matches!(s.rsplit('/').next(),Some("uke-guest-shell"|"-uke-guest-shell"))) {std::process::exit(i32::from(usb::tools::guest(&args[1..]).is_err()));}
    match args.get(1).map(String::as_str) {
        #[cfg(not(test))]
        Some("--installation") if args.len() == 2 => {
            std::process::exit(unsafe { report_install() })
        }
        Some("--repair-offline") if args.len() == 3 && unsafe { getppid() } == 1 => {
            unsafe {
                prctl(4, 0usize, 0usize, 0usize, 0usize);
            }
            if repair::offline_broker(&args[2]).is_err() {
                std::process::exit(1);
            }
        }
        Some("--ram-network") if args.len()==2 && unsafe{getppid()}==1=>{
            if repair::guest_broker().is_err(){std::process::exit(1)}
        }
        Some("--sensor-service") if args.len()==2 && unsafe{getppid()}==1=>std::process::exit(sensors::supervise()),
        Some("--network-offline" | "--network-usb" | "--files-only")
            if args.len() == 4 && unsafe { getppid() } == 1 =>
        {
            unsafe {
                prctl(4, 0usize, 0usize, 0usize, 0usize);
            }
            ramnet::OFFLINE.store(args[1] == "--files-only", std::sync::atomic::Ordering::Relaxed);
            ramnet::MEDIA.store(
                args[1] == "--network-usb",
                std::sync::atomic::Ordering::Relaxed,
            );
            if repair::network_broker(&args[2], &args[3]).is_err() {
                std::process::exit(1)
            }
        }
        Some("--offline-terminal") if args.len() == 3 && unsafe { getppid() } == 1 => {
            if usb::tools::local::worker(&args[2]).is_err() { std::process::exit(1) }
        }
        Some("--offline-files" | "--offline-chroot")
            if args.len() == 3 && unsafe { getppid() } == 1 =>
        {
            if files::offline_session(&args[2], args[1] == "--offline-chroot").is_err() {
                std::process::exit(1);
            }
        }
        Some("--usb-worker")
            if args.len() == 4 && unsafe { getppid() } == 1 =>
        {
            if usb::worker(&args[2], &args[3]).is_err() {
                std::process::exit(1)
            }
        }
        Some("--mtp") if args.len() == 4 && unsafe { getppid() } == 1 && usb::qualified() => {
            if mtp::worker(&args[2], true, args[3] != "rw").is_err() {
                std::process::exit(1);
            }
        }
        Some("--network-status" | "--network-scan" | "--image-status") if args.len() == 2 => {
            if network::report(&args[1]).is_err() {
                std::process::exit(1)
            }
        }
        Some(
            op @ ("--firmware-update" | "--firmware-apply" | "--firmware-audit" | "--check"
            | "--recovery-plan" | "--recovery-update" | "--recovery-sync" | "--reboot-recovery" | "--status"),
        ) if args.len() == 2 => {
            if let Err(err) = deploy::command(op) {
                eprintln!("Uke Recovery {op} failed. {err}");
                std::process::exit(1)
            }
        }
        Some("--version") => println!("Uke Recovery {VERSION}"),
        Some("--runtime-archive") if args.len() == 4 => {
            if let Err(err) = compose::runtime_archive(Path::new(&args[2]), Path::new(&args[3])) {
                eprintln!("Uke Recovery runtime archive failed. {err}");
                std::process::exit(1)
            }
        }
        Some("--compose") if args.len() == 4 => {
            if let Err(err) = compose::compose(&args[2], Path::new("/"), Path::new(&args[3])) {
                eprintln!("Uke Recovery compose failed. {err}");
                std::process::exit(1)
            }
        }
        Some("--show-log") if args.len() == 2 => match recovery_log::show_installed() {
            Ok(text) => print!("{text}"),
            Err(err) => {
                eprintln!("Uke Recovery log: {err}");
                std::process::exit(1)
            }
        },
        Some("--preview") => {
            let n = args[2].parse::<i32>().unwrap();
            assert!((0..80).contains(&n) && n % 10 <= 8 || n == 99 || (100..=999).contains(&n));
            let font = CString::new(args[3].as_str()).unwrap();
            std::process::exit(preview(n, &font));
        }
        _ => std::process::exit(64),
    }
}
#[cfg(test)]
mod tests {
    #[test]
    fn early_identity_guard_is_exact() {
        assert!(board_matches("xiaomi,uke\0qcom,sm7675"));
        for id in ["", "xiaomi,uke", "xiaomi,uke2\0qcom,sm7675", "xiaomi,uke\0qcom,sm76750"] {
            assert!(!board_matches(id));
        }
        assert!(!supported_model("Uke"));
        assert!(!supported_model(""));
        assert!(supported_model("POCO Pad X1") && supported_model("Xiaomi Pad 7"));
    }
    #[test]
    fn early_record_is_numeric_only() {
        let s=boot_summary(|key| match key {
            "bootconfig_raw_size"=>"815", "bootconfig_gap_offset"=>"812",
            "bootconfig_error_offset"=>"813", "identity_valid"=>"0", _=>"private\nvalue",
        }.to_owned());
        assert_eq!(s,"identity=0 selected=-1 raw=815 nodes=-1 gap=812 tail=-1 error=813");
    }
    use super::*;
    #[test]
    fn panel_failure_only_restarts_before_first_frame() {
        let mut restarted = 0;
        for rc in [0, 2, -1] {
            on_panel_failure(rc, || restarted += 1);
        }
        assert_eq!(restarted, 0);
        on_panel_failure(1, || restarted += 1);
        assert_eq!(restarted, 1);
    }
    #[test]
    fn display_requires_typec_bridge() {
        let modules = DISPLAY_CHAIN.join("\n");
        assert!(has_display_chain(&modules));
        assert!(!has_display_chain(&format!("pmic_glink\n{modules}")));
        let init = include_str!("initramfs.sh");
        assert!(has_display_chain(init));
        assert!(init.find("\nqrtr\n").unwrap() < init.find("\nqcom_pd_mapper\n").unwrap());
        for name in DISPLAY_CHAIN {
            let incomplete = modules.lines().filter(|line| *line != name).collect::<Vec<_>>().join("\n");
            assert!(!has_display_chain(&incomplete), "{name}");
        }
    }
    #[test]
    fn usb_prompt_survives_footer_but_not_lock() {
        let mut b = Backend { touched:true, device:Some("/dev/null".into()), users:vec![CString::new("demo").unwrap()], ..Default::default() };
        let call = |b: &mut Backend, id| action(b,id,std::ptr::null(),std::ptr::null());
        assert_eq!(call(&mut b,88),0);
        assert_eq!(status(&mut b,12),0);
        assert_eq!(b.usb_intent.map(|v|v.0),Some(82));
        assert_eq!(call(&mut b,82),9);
        assert_eq!(call(&mut b,53),0);
        assert!(b.usb_intent.is_none());
    }
    #[test]
    fn network_requires_local_touch_valid_install_and_new_login() {
        let mut b = Backend::default();
        let call = |b: &mut Backend, id| action(b, id, std::ptr::null(), std::ptr::null());
        for id in [54, 56, 58, 60, 65, 66, 70, 71, 74, 75, 76, 80, 82, 85, 86, 87, 88, 105, 106] {
            assert_eq!(call(&mut b, id), 9)
        }
        assert_eq!(call(&mut b, 50), 0);
        assert_eq!(call(&mut b, 71), 4);
        assert_eq!(status(&mut b, 15), 11);
        assert_eq!(call(&mut b, 70), 9);
        b.resume_user = Some(("demo".into(), 1000, 1000));
        b.network_ready = true;
        assert_eq!(status(&mut b, 12), 0);
        assert!(b.network_ready);
        assert_eq!(call(&mut b, 66), 9);
        assert_eq!(call(&mut b, 53), 0);
        assert!(!b.network_ready);
        assert_eq!(call(&mut b, 77), 9);
        assert!(b.resume_user.is_none());
        assert_eq!(status(&mut b, 8), -1);
    }
    #[test]
    fn e2fsck_readonly_prompt() {
        let mut text = vec![b'x'; 4094];
        text.extend_from_slice(b"Fix? no\n");
        assert!(fs_findings(&text[..]));
        assert!(!fs_findings(
            &b"Pass 5: Checking group summary information\n"[..]
        ));
    }
    #[test]
    fn rotation() {
        let mut o = Orientation::default();
        let t = Instant::now();
        for n in 0..4 {
            assert_eq!(o.observe(n, t), -1);
            assert_eq!(o.observe(n, t + Duration::from_millis(599)), -1);
            assert_eq!(o.observe(n, t + Duration::from_millis(600)), n);
            assert_eq!(o.observe(-2, t), -2);
        }
    }
    #[test]
    fn disk_needs_confirmation() {
        let mut b = Backend::default();
        let request = |b: &mut Backend, id| action(b, id, std::ptr::null(), std::ptr::null());
        assert_eq!(request(&mut b, 13), 2);
        assert_eq!(request(&mut b, 52), 0);
        assert_eq!(request(&mut b, 13), 1);
        request(&mut b, 53);
        assert_eq!(request(&mut b, 13), 2);
    }
    #[test]
    fn slots() {
        assert_eq!(
            observed(
                "androidboot.slot_suffix=_a",
                "androidboot.slot_suffix = \"_b\""
            ),
            0
        );
        assert_eq!(slot("androidboot.slot_suffix=_b"), 2);
        assert_eq!(
            slot("androidboot.slot_suffix=_a androidboot.slot_suffix=_b"),
            0
        );
        assert_eq!(slot("androidboot.slot_suffix=_z"), 0);
    }
}

#[test]
fn planner_never_detaches_an_unverified_system() {
    let mut b = Backend::default();
    assert!(!b.planner_authorized());
    for touched in [false, true] {
        b.touched = touched;
        for op in 62..=64 {
            assert_ne!(action(&mut b, op, std::ptr::null(), std::ptr::null()), 0);
            assert_eq!(status(&mut b, 13), 0);
        }
    }
}

#[test]
fn recovery_rotation_from_mounted_iio_axes() {
    let root=std::env::temp_dir().join(format!("uke-accel-{}",std::process::id()));
    fs::create_dir(&root).unwrap();
    for kind in ["accel","gravity"]{
        fs::write(root.join("name"),format!("uke-ssc-{kind}\n")).unwrap();
        let field=|k:&str|root.join(format!("in_{kind}_{k}"));
        fs::write(field("scale"),"0.000001\n").unwrap();
        fs::write(field("mount_matrix"),"0, 1, 0; -1, 0, 0; 0, 0, 1\n").unwrap();
        for (x,y,z,r) in [(-9800000,0,0,2),(0,9800000,0,3),(9800000,0,0,0),(0,-9800000,0,1),
            (0,0,9800000,-1), (7500000,-100000,6300000,0), (0,-7500000,6300000,1),
            (3100000,0,9200000,-1), (6800000,6800000,0,-1), (14000000,0,0,-1)]{
            for (key,val) in [("x_raw",x),("y_raw",y),("z_raw",z)]{fs::write(field(key),val.to_string()).unwrap();}
            assert_eq!(sample(&root),Some(r));
        }
        fs::write(field("x_raw"),"NaN").unwrap();
        assert_eq!(sample(&root),None);
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn ram_terminal_requires_matching_live_owner_and_local_touch(){
    use std::os::unix::net::UnixStream;
    let (channel,_peer)=UnixStream::pair().unwrap();
    let mut b=Backend{network_active:true,sharing:true,network_owner:Some((1000,1000)),
        link:Some(fedora::Link(channel)),..Default::default()};
    assert_eq!(b.shared_terminal_owner(),None);
    b.touched=true;
    assert_eq!(b.shared_terminal_owner(),Some((1000,1000)));
    b.resume_user=Some(("local".into(),1001,1000));
    assert_eq!(b.shared_terminal_owner(),None);
    b.resume_user=Some(("local".into(),1000,1000));
    assert_eq!(b.shared_terminal_owner(),Some((1000,1000)));
    b.guest_active=true;
    assert_eq!(b.shared_terminal_owner(),None);
    b.guest_active=false;
    b.layout_frozen=true;
    assert_eq!(b.shared_terminal_owner(),None);
    b.layout_frozen=false;
    let fd=status(&mut b,8);
    assert_eq!(action(&mut b,109,std::ptr::null(),std::ptr::null()),0);
    assert!(b.network_active && b.sharing && fd>=0 && status(&mut b,8)==fd);
    b.link=None;
    assert_eq!(b.shared_terminal_owner(),None);
}
#[test]
fn settings_require_same_unlocked_network_owner(){
    use std::os::unix::net::UnixStream;
    let (channel,peer)=UnixStream::pair().unwrap();
    let mut b=Backend{touched:true,network_active:true,network_owner:Some((1000,1000)),
        network_files:Some(fedora::Link(channel)),..Default::default()};
    assert!(!b.preferences_session());
    b.resume_user=Some(("local".into(),1001,1000));
    assert!(!b.preferences_session());
    b.resume_user=Some(("local".into(),1000,1000));
    assert!(b.preferences_session());
    b.guest_active=true;
    assert!(!b.preferences_session());
    b.guest_active=false;
    // A parallel test may fork before exec. Disconnect even if it inherited the fd.
    peer.shutdown(std::net::Shutdown::Both).unwrap();
    drop(peer);
    assert!(!b.preferences_session());
}

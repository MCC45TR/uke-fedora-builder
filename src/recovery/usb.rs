// SPDX-License-Identifier: MIT
use super::{mount_fs, umount};
use std::{
    fs,
    io::{self, Read, Seek},
    os::fd::AsRawFd,
    os::unix::fs::symlink,
    path::Path,
    process::{Child, Command},
};
const BASE: &str = "/sys/kernel/config/usb_gadget/uke";
// Match the qualified Uke Control USB gadget. USB speed is a ceiling,
// never a claim about the connected cable, PHY or negotiated data rate.
fn configure_usb(g: &Path) -> io::Result<()> {
    for (key, value) in [
        ("idVendor", "0x1d6b"),
        ("idProduct", "0x0104"),
        ("bcdUSB", "0x0320"),
        ("bDeviceClass", "0xEF"),
        ("bDeviceSubClass", "2"),
        ("bDeviceProtocol", "1"),
        ("max_speed", "super-speed-plus"),
    ] {
        fs::write(g.join(key), value)?;
    }
    Ok(())
}
const QUALIFICATION: &str = "/etc/uke-recovery/usb-acceptance";
pub fn qualified() -> bool {
    // Only an immutable release initramfs can carry measured acceptance.
    // Never import this record from installed Fedora or removable media.
    let Ok(stamp) = fs::read_to_string(QUALIFICATION) else {
        return false;
    };
    let Ok(image) = super::reset::digest(Path::new("/init")) else {
        return false;
    };
    stamp
        == format!(
            "xiaomi,uke {} {image} touch=passed auth=passed\n",
            super::VERSION
        )
}

#[path = "adb.rs"]
mod adb;

use crate::{fedora, read, Backend, ROOT};
use std::{
    ffi::{c_char, CStr, CString},
    fs::File,
    io::Write,
    os::{
        fd::{FromRawFd, OwnedFd},
        unix::{
            fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
            net::UnixDatagram,
        },
    },
    path::PathBuf,
    process::Stdio,
};

fn denied() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}
fn check(q: bool) -> io::Result<()> {
    if q {
        Ok(())
    } else {
        Err(denied())
    }
}
const RAM:&str="/run/uke-upload";
const PAYLOAD:&str="/run/uke-upload/payload.zip";
fn accepted_size(len:u64)->bool {
    unsafe extern "C" { fn oem_size(n:u64)->i32; }
    (64 << 20..=MAX_RAM_ZIP).contains(&len) || unsafe { oem_size(len) == 1 }
}
const MAX_RAM_ZIP:u64=3072<<20;
fn available()->u64{
    crate::read("/proc/meminfo").lines().find_map(|s|s.strip_prefix("MemAvailable:")?.split_whitespace().next()?.parse::<u64>().ok()).unwrap_or(0)*1024
}
fn ram_dir()->io::Result<()>{
    check(available()>=(64<<20)+(2<<30))?;
    if !Path::new(RAM).exists(){fs::DirBuilder::new().mode(0o700).create(RAM)?;}
    if !crate::read("/proc/self/mountinfo").lines().any(|s|s.split_whitespace().nth(4)==Some(RAM)&&s.contains(" - tmpfs ")){
        check(mount_fs("tmpfs",RAM,"tmpfs",14,"mode=0700,size=3072m,nr_inodes=16,noswap"))?;
    }
    check(!Path::new(PAYLOAD).try_exists()?)
}
pub(crate) fn stage_local(mut input: File)->io::Result<()> {
    let n=input.metadata()?.len();
    check(accepted_size(n) && local_transport())?;
    ram_dir()?;
    check(available()>=n+(2<<30))?;
    let mut tmp=temporary(Path::new(RAM))?;
    check(io::copy(&mut input,&mut tmp)?==n)?;
    publish(&tmp,&File::open(RAM)?,"payload.zip")
}
pub fn receive(b:&mut Backend,adb:bool)->io::Result<()> {
    check(local_transport() && b.touched && b.serial.is_none() && b.session.is_none()
        && b.adb.is_none() && (!b.sharing || b.network_active) && !b.provision_media
        && !b.layout_frozen && (adb || !b.file_usb))?;
    ram_dir()?;
    if adb {
        b.adb=Some(Session::start("",96,"1000:1000",true)?);
        return Ok(())
    }
    let dev=crate::reset::media().ok_or_else(denied)?;
    check(crate::repair::external_device(&dev))?;
    check(["exfat","vfat","ext4"].iter().any(|f|mount_fs(&dev,"/usb",f,15,if *f=="ext4"{"noload"}else{""})))?;
    let result=(||{
        let mut files=fs::read_dir("/usb")?.filter_map(Result::ok).filter(|e|e.file_type().is_ok_and(|f|f.is_file())&&e.file_name().as_encoded_bytes().ends_with(b".zip") && e.metadata().is_ok_and(|m|accepted_size(m.len())));
        let path=files.next().ok_or_else(denied)?.path();
        check(files.next().is_none())?;
        let source=File::options().read(true).custom_flags(0x20000).open(path)?;
        let length=source.metadata()?.len();
        check(accepted_size(length) && available()>=length+(2<<30))?;
        let mut source=source.take(length);
        let mut target=temporary(Path::new(RAM))?;
        check(io::copy(&mut source,&mut target)?==length)?;
        publish(&target,&File::open(RAM)?,"payload.zip")
    })();
    check(unsafe{umount(c"/usb".as_ptr())}==0)?;
    result
}
pub fn clear_upload(b:&Backend)->io::Result<()>{
    check(local_transport()&&b.touched&&b.session.is_none()&&b.adb.is_none())?;
    fs::remove_file(PAYLOAD)
}
fn space(f: &File, needed: u64) -> io::Result<()> {
    unsafe extern "C" {
        fn fstatvfs(fd: i32, buf: *mut u64) -> i32;
    }
    let mut v = [0; 16];
    check(
        unsafe { fstatvfs(f.as_raw_fd(), v.as_mut_ptr()) } == 0
            && v[1].saturating_mul(v[4]) >= needed.saturating_add(2 << 30)
            && (v[5] == 0 || v[7] > 1024),
    )
}
pub(super) fn temporary(folder: &Path) -> io::Result<File> {
    #[cfg(target_arch = "aarch64")]
    const DIRECTORY: i32 = 1 << 14;
    #[cfg(not(target_arch = "aarch64"))]
    const DIRECTORY: i32 = 1 << 16;
    File::options()
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(0o20000000 | DIRECTORY)
        .open(folder)
}
pub(super) fn publish(file: &File, dir: &File, name: &str) -> io::Result<()> {
    unsafe extern "C" {
        fn linkat(from: i32, old: *const c_char, to: i32, new: *const c_char, flags: i32) -> i32;
    }
    let dst = CString::new(name).map_err(io::Error::other)?;
    file.sync_all()?;
    // AT_EMPTY_PATH on the original O_TMPFILE descriptor, no overwrite.
    if unsafe {
        linkat(
            file.as_raw_fd(),
            c"".as_ptr(),
            dir.as_raw_fd(),
            dst.as_ptr(),
            0x1000,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    dir.sync_all()
}

const DATA: &str = "/system/var/lib/uke-recovery";
const MAX_KEYS: usize = 8;
fn private(path: &Path, create: bool) -> io::Result<()> {
    if create && !path.try_exists()? {
        fs::DirBuilder::new().mode(0o700).create(path)?;
    }
    let m = path.symlink_metadata()?;
    check(m.is_dir() && m.uid() == 0 && m.mode() & 0o777 == 0o700)
}
fn vault(create: bool) -> io::Result<PathBuf> {
    for path in ["/system", "/system/var", "/system/var/lib"] {
        let m = fs::symlink_metadata(path)?;
        check(m.is_dir() && m.uid() == 0 && m.mode() & 0o022 == 0)?;
    }
    let root = Path::new(DATA);
    private(root, create)?;
    let dir = root.join("adb");
    private(&dir, create)?;
    Ok(dir)
}
fn keyring(uid: u32) -> io::Result<Vec<(PathBuf, adb::Key)>> {
    let dir = vault(false)?;
    let mut keys = vec![];
    for i in 0..MAX_KEYS {
        let path = dir.join(format!("{uid}-{i}"));
        if !path.try_exists()? {
            continue;
        }
        let m = path.symlink_metadata()?;
        check(
            m.is_file()
                && m.nlink() == 1
                && m.uid() == 0
                && m.mode() & 0o777 == 0o600
                && m.len() == 524,
        )?;
        let k = fs::read(&path)?.try_into().map_err(|_| denied())?;
        check(adb::valid(&k))?;
        keys.push((path, k));
    }
    Ok(keys)
}
fn remember(uid: u32, k: &adb::Key) -> io::Result<()> {
    let dir = vault(false)?;
    let keys = keyring(uid)?;
    check(keys.len() < MAX_KEYS && adb::valid(k))?;
    let name = (0..MAX_KEYS)
        .map(|i| format!("{uid}-{i}"))
        .find(|name| !dir.join(name).exists())
        .ok_or_else(denied)?;
    let mut f = temporary(&dir)?;
    f.write_all(k)?;
    publish(&f, &File::open(&dir)?, &name)
}

// Standalone ACM never holds an installed filesystem open. The shell uses
// a bounded, per-user RAM workspace. Backing out of a view is not a logout.
pub fn background(b:&mut Backend,uid:u32,gid:u32)->i32 {
    if !b.touched || b.session.is_some() || b.adb.is_some() || b.serial.is_some() || b.layout_frozen
        || b.provision_media || !(1000..65534).contains(&uid) || gid==0 {return 9;}
    let dev=b.device.as_deref().unwrap_or("");
    match Session::start(dev,82,&format!("{uid}:{gid}"),true) {
        Ok(s)=>{b.serial=Some(s);crate::recovery_log::note("USB mode=82 awaiting host");0}
        Err(e)=>{crate::recovery_log::note(&format!("USB mode=82 failed kind={:?} errno={:?}",e.kind(),e.raw_os_error()));
          if e.kind()==io::ErrorKind::NotConnected {7}else{8}}
    }
}
pub fn parallel_usb(b:&mut Backend,mode:i32)->i32 {
    if !b.network_active || !b.sharing || !b.preferences_session() || b.serial.is_some()
        || b.adb.is_some() || b.session.is_some() || b.provision_media
        || !matches!(mode,12|59|80|81|83|84) || std::process::id()!=1 {return 9;}
    let Some((name,uid,gid))=b.resume_user.as_ref() else{return 9};
    let Some(dev)=b.device.as_deref() else{return 9};
    // Mount the same verified writable superblock with noexec in PID 1.
    // Never borrow a path from a network client or reuse its control socket.
    match Session::start_checked(dev,mode,name,true,Some((*uid,*gid))) {
        Ok(s)=>{b.adb=Some(s);crate::recovery_log::note(&format!("USB mode={mode} alongside file service"));0}
        Err(e)=>{crate::recovery_log::note(&format!("USB mode={mode} failed kind={:?} errno={:?}",e.kind(),e.raw_os_error()));8}
    }
}
pub fn open(b: &mut Backend, id: i32, name: &str) -> i32 {
    let interactive = matches!(id, 80 | 82);
    let approved = consent(b.usb_intent.take(), id, Instant::now());
    if !b.touched
        || (interactive && !approved)
        || (!interactive && !qualified())
        || b.session.is_some()
        || b.adb.is_some()
        || b.layout_frozen
        || b.provision_media
        || b.file_user.as_deref().is_some_and(|x| x != name)
        || !b.users.iter().any(|u| u.as_bytes() == name.as_bytes())
    {
        return 2;
    }
    if id==82 {
        let Ok(who)=fedora::account_at(name,Path::new(ROOT)) else{return 4};
        return background(b,who.uid,who.gid);
    }
    b.logout();
    let Some(device) = b.device.as_deref() else {
        return 2;
    };
    if b.layout_frozen
        || super::partition().as_deref() != Some(device)
        || unsafe { umount(c"/system".as_ptr()) } != 0
    {
        return 2;
    }
    let dev = b.device.take().unwrap();
    b.users.clear();
    match Session::start(&dev, id, name, approved) {
        Ok(session) => b.session = Some(session),
        Err(e) => {
            crate::recovery_log::note(&format!("USB mode={id} failed kind={:?} errno={:?}",e.kind(),e.raw_os_error()));
            b.discover();
            return if e.kind()==io::ErrorKind::NotConnected {7} else {8};
        }
    }
    crate::recovery_log::note(&format!("USB mode={id} {}",if id==80 {"awaiting host"}else{"configured"}));
    0
}

use std::time::{Instant, Duration};
fn consent(intent: Option<(i32, Instant)>, id: i32, now: Instant) -> bool {
    matches!(id, 80 | 82) && intent.is_some_and(|(selected, at)|
        selected == id && now.checked_duration_since(at).is_some_and(|age| age < Duration::from_secs(120)))
}
fn local_transport() -> bool {
    crate::repair::local_allowed() &&
        fs::read_link("/proc/1/exe").is_ok_and(|p|p==Path::new("/init")) &&
        std::env::current_exe().is_ok_and(|p|p==Path::new("/init"))
}

#[path="usb_diag.rs"]
pub(crate) mod diag;
struct Channel {
    serial: bool,
    pair:Option<(String,String,Instant)>,
    ipc: UnixDatagram,
    uid: u32,
    pending: Option<adb::Key>,
    status: String,
    stage: Option<File>,
    sideload: bool,
}
impl Channel {
    fn update(&mut self) -> io::Result<()> {
        let mut buf = [0u8; 525];
        for _ in 0..8 {
            let n = match self.ipc.recv(&mut buf) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                r => r?,
            };
            if self.serial && buf[..n].starts_with(b"Kssh-ed25519 ") {
                let result=if let Some((line,hash))=std::str::from_utf8(&buf[1..n]).ok().and_then(|line|crate::remote::pairing::fingerprint(line).map(|h|(line,h))) {
                    self.pair=Some((line.to_owned(),hash.clone(),Instant::now()));
                    format!("Confirm in Connections > SSH within 2 minutes: {hash}")
                }else{"Invalid Ed25519 public key".into()};
                self.ipc.send(result.as_bytes())?;
                continue;
            }
            if let [b'?', code] = buf[..n] {
                check(!self.sideload && self.pending.is_none())?;
                let answer = diag::report(code).ok_or_else(denied)?;
                self.ipc.send(answer.as_bytes())?;
                continue;
            }
            check(!self.serial)?;
            match &buf[..n] {
                b"A" => self.status = "ready".into(),
                [b'%', percent] if *percent <= 100 => self.status = format!("{percent}%"),
                b"P" => {
                    let stage = self.stage.take().ok_or_else(denied)?;
                    let len = stage.metadata()?.len();
                    let (name, max) = if self.sideload {
                        ("sideload.zip", 16_u64 << 30)
                    } else {
                        ("sideload.zip.asc", 65536)
                    };
                    let (dir,name)=if self.uid==0{
                        check(self.sideload&&accepted_size(len))?;
                        (Path::new(RAM).to_owned(),"payload.zip")
                    }else{(Path::new(DATA).join("downloads"),name)};
                    if (1..=max).contains(&len) && publish(&stage, &File::open(dir)?, name).is_ok()
                    {
                        self.status = "staged".into();
                        self.ipc.send(b"Y")?;
                    } else {
                        self.status = "failed".into();
                        self.ipc.send(b"N")?;
                    }
                }
                bytes if n == 524 && self.pending.is_none() => {
                    let key = bytes.try_into().unwrap();
                    check(adb::valid(&key))?;
                    self.pending = Some(key);
                }
                _ => return Err(denied()),
            }
        }
        Ok(())
    }
    fn approval(&mut self, op: i32, expected: &str) -> io::Result<()> {
        let k = self.pending.as_ref().ok_or_else(denied)?;
        check(expected.len() == 64 && adb::fingerprint(k) == expected)?;
        if op == 3 {
            check(self.uid!=0)?;
            remember(self.uid, k)?
        }
        self.ipc.send(if op == 4 { b"N" } else { b"Y" })?;
        self.pending = None;
        Ok(())
    }
}

// A pending USB grant has a short lifetime. Disconnect after enumeration
// always requires fresh touchscreen consent, even inside the original window.
fn link_live(until: &mut Option<Instant>, configured: bool, now: Instant) -> bool {
    if until.is_some_and(|deadline| now >= deadline) { return false; }
    if configured { *until = None; }
    configured || until.is_some()
}

#[test]
fn pending_usb_grant_is_bounded_and_not_reusable() {
    let now = Instant::now();
    let end = now + Duration::from_secs(20);
    let mut until = Some(end);
    assert!(link_live(&mut until, false, now));
    assert!(link_live(&mut until, true, now));
    assert!(until.is_none());
    assert!(!link_live(&mut until, false, now));
    assert!(!link_live(&mut Some(end), false, end));
    assert!(!link_live(&mut Some(end), true, end));
}

pub struct Session {
    waiting: Option<Instant>,
    bind_adb: Option<String>,
    workers: Vec<Child>,
    monitor: File,
    mounted: bool,
    ffs: Option<CString>,
    channel: Option<Channel>,
}
impl Session {
    pub(super) fn adb_owner(&self) -> Option<u32> {
        self.channel.as_ref().filter(|c| !c.serial && !c.sideload).map(|c|c.uid)
    }
    fn start(device: &str, id: i32, name: &str, approved: bool) -> io::Result<Self> {
        Self::start_checked(device,id,name,approved,None)
    }
    fn start_checked(device:&str,id:i32,name:&str,approved:bool,owner:Option<(u32,u32)>)->io::Result<Self>{
        let trusted = if matches!(id, 80 | 82 | 96) {approved && local_transport()} else {qualified()};
        check(
            trusted
                && (matches!(id,82|96) || super::partition().as_deref() == Some(device))
                && matches!(id, 12 | 13 | 59 | 80..=84 | 96),
        )?;
        check(matches!(id,82|96) ||
            fs::read_to_string("/proc/self/mountinfo")?
                .lines()
                .all(|line| line.split_whitespace().nth(4) != Some("/system")),
        )?;
        let devices = fs::read_dir("/sys/class/udc")?.collect::<Result<Vec<_>, _>>()?;
        if devices.is_empty() {return Err(io::ErrorKind::NotConnected.into())}
        check(devices.len() == 1)?;
        let controller = devices[0].file_name().into_string().map_err(|_| denied())?;
        let g = Path::new(BASE);
        let monitor = File::open(format!("/sys/class/udc/{controller}/state"))?;
        fs::create_dir(g)?;
        let mut session = Self {
            waiting: matches!(id,80|82|96).then(|| Instant::now()+Duration::from_secs(20)),
            bind_adb: None,
            workers: vec![],
            monitor,
            mounted: false,
            ffs: None,
            channel: None,
        };
        configure_usb(g)?;
        fs::create_dir(g.join("strings/0x409"))?;
        fs::write(g.join("strings/0x409/product"), super::preferences::model())?;
        fs::write(g.join("strings/0x409/manufacturer"), "Xiaomi")?;
        fs::write(g.join("strings/0x409/serialnumber"), "UkeRecovery")?;
        fs::create_dir(g.join("configs/c.1"))?;
        let serial = matches!(id, 82..=84);
        if id == 13 {
            let f = g.join("functions/mass_storage.linux");
            fs::create_dir(&f)?;
            fs::write(f.join("lun.0/ro"), "0")?;
            fs::write(f.join("lun.0/file"), device)?;
            symlink(f, g.join("configs/c.1/linux"))?;
        } else {
            if id != 82 {
                let ro = matches!(id, 12 | 83);
                let ram=id==96;
                let uid=if ram {0} else {
                    check(crate::volume::mount(device, if ro && owner.is_none() { 15 } else { 14 }))?;
                    session.mounted=true;
                    if ro && owner.is_some(){
                        // Apply read-only to this mount, never to the network superblock.
                        check(mount_fs("",ROOT,"",4096|32|15,""))?;
                    }
                    let who=fedora::account_at(name,Path::new(ROOT))?;
                    if let Some(expected)=owner {
                        check(expected==(who.uid,who.gid) &&
                            crate::repair::checked_root(device,!ro) &&
                            crate::auth::admins(Path::new(ROOT),None).is_some_and(|a|a.iter().any(|n|n==name)))?;
                    }
                    who.uid
                };
                let adb=matches!(id,80|81|96);
                let function = if adb { "adb" } else { "mtp" };
                let dir = if adb { "/dev/adb" } else { "/dev/mtp" };
                let f = g.join(format!("functions/ffs.{function}"));
                fs::create_dir(&f)?;
                symlink(f, g.join("configs/c.1/home"))?;
                fs::create_dir_all(dir)?;
                check(mount_fs(function, dir, "functionfs", 14, ""))?;
                session.ffs = Some(CString::new(dir).unwrap());
                let mut cmd = Command::new("/init");
                cmd.env_clear();
                if adb {
                    let sideload = id == 81||ram;
                    let folder=if ram{Path::new(RAM).to_owned()}else{vault(true)?;Path::new(DATA).join("downloads")};
                    private(&folder, true)?;
                    let stage = temporary(&folder)?;
                    let (ipc, child) = UnixDatagram::pair()?;
                    ipc.set_nonblocking(true)?;
                    cmd.args([
                        "--usb-worker",
                        if ram{"ram-sideload"} else if sideload { "sideload" } else { "adb" },
                        name,
                    ])
                    .stdin(Stdio::from(OwnedFd::from(child)))
                    .stdout(stage.try_clone()?);
                    session.channel = Some(Channel {
                        serial: false, pair:None,
                        ipc,
                        uid,
                        pending: None,
                        status: "waiting".into(),
                        stage: Some(stage),
                        sideload,
                    });
                } else {
                    cmd.args(["--mtp", name, if ro { "ro" } else { "rw" }]);
                }
                session.workers.push(cmd.spawn()?);
                if matches!(id,80|96) {
                    session.bind_adb = Some(controller);
                    return Ok(session);
                }
                let ep = Path::new(dir).join(if adb { "ep2" } else { "ep3" });
                for _ in 0..100 {
                    if ep.exists() {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(20));
                }
                check(ep.exists() && session.workers[0].try_wait()?.is_none())?;
            }
            if serial {
                let f = g.join("functions/acm.shell");
                fs::create_dir(&f)?;
                symlink(f, g.join("configs/c.1/console"))?;
            }
        }
        fs::write(g.join("UDC"), &controller)?;
        if serial {
            let (ipc, child) = UnixDatagram::pair()?;
            ipc.set_nonblocking(true)?;
            if id == 82 {
                session.channel=Some(Channel {serial:true,pair:None,ipc,uid:name.split_once(':').and_then(|p|p.0.parse().ok()).ok_or_else(denied)?,pending:None,status:String::new(),stage:None,sideload:false});
            }
            session.workers.push(
                Command::new("/init")
                    .env_clear()
                    .stdin(Stdio::from(OwnedFd::from(child)))
                    .args(["--usb-worker", if id==82 {"serial"} else {"composite"}, name])
                    .spawn()?,
            );
        }
        if id == 82 { return Ok(session); }
        for _ in 0..200 {
            if session.connected() {
                return Ok(session);
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        Err(io::ErrorKind::NotConnected.into())
    }
    pub fn ipc(&self)->i32 {self.channel.as_ref().map_or(-1,|ch|ch.ipc.as_raw_fd())}
    pub fn fd(&self) -> i32 {
        self.monitor.as_raw_fd()
    }
    pub fn pending(&self) -> bool { self.waiting.is_some() }
    pub fn connected(&mut self) -> bool {
        let pending = self.pending();
        let mut state = String::new();
        if self.monitor.rewind().is_err() || self.monitor.read_to_string(&mut state).is_err() {
            return false;
        }
        if !self.workers.iter_mut().all(|child| matches!(child.try_wait(), Ok(None))) {
            crate::recovery_log::note("USB worker exited");
            return false;
        }
        if self.bind_adb.is_some() && Path::new("/dev/adb/ep2").exists() {
            if self.waiting.is_none_or(|end| Instant::now() >= end) {return false}
            let controller = self.bind_adb.take().unwrap();
            if fs::write(Path::new(BASE).join("UDC"), controller).is_err() {
                crate::recovery_log::note("USB ADB bind failed");
                return false;
            }
        }
        let configured = self.bind_adb.is_none() && state.trim() == "configured";
        if !link_live(&mut self.waiting, configured, Instant::now()) {
            if pending { crate::recovery_log::note("USB host configuration timed out"); }
            return false;
        }
        if pending && configured { crate::recovery_log::note("USB host configured"); }
        !configured || self.channel.as_mut().is_none_or(|ch| ch.update().is_ok())
    }
}
impl Drop for Session {
    fn drop(&mut self) {
        let g = Path::new(BASE);
        let _ = fs::write(g.join("UDC"), "\n");
        for child in &mut self.workers {
            let _ = child.kill();
            let _ = child.wait();
        }
        self.channel.take();
        for link in ["linux", "home", "console"] {
            let _ = fs::remove_file(g.join("configs/c.1").join(link));
        }
        let _ = fs::write(g.join("functions/mass_storage.linux/lun.0/file"), "\n");
        if let Some(dir) = &self.ffs {
            unsafe {
                umount(dir.as_ptr());
            }
        }
        for func in ["mass_storage.linux", "ffs.adb", "ffs.mtp", "acm.shell"] {
            let _ = fs::remove_dir(g.join("functions").join(func));
        }
        let _ = fs::remove_dir(g.join("configs/c.1"));
        let _ = fs::remove_dir(g.join("strings/0x409"));
        let _ = fs::remove_dir(g);
        if self.mounted {
            unsafe {
                umount(c"/system".as_ptr());
            }
        }
    }
}

#[path="shell.rs"]
pub(crate) mod tools;

// A cloned mount namespace would keep Fedora mounted read-only even after
// PID 1 unmounts it to start the private NetworkManager session. Release
// only our own copy, before creating the RAM home or dropping privileges.
fn isolate_workspace(system: &CStr) -> io::Result<()> {
    unsafe extern "C" { fn unshare(flags: i32) -> i32; }
    check(unsafe { unshare(0x20000) } == 0 && mount_fs("", "/", "", 0x40000 | 0x4000, ""))?;
    if unsafe { umount(system.as_ptr()) } != 0 {
        let err = io::Error::last_os_error();
        // No mount when networking was started first or Fedora is absent.
        if !matches!(err.raw_os_error(), Some(22 | 2)) {
            return Err(err);
        }
    }
    Ok(())
}

#[test]
#[ignore = "run in a private mount namespace with CAP_SYS_ADMIN"]
fn serial_releases_inherited_mount() {
    let path = std::env::temp_dir().join(format!("uke-serial-{}", std::process::id()));
    fs::create_dir(&path).unwrap();
    let dst = path.to_str().unwrap();
    let c = CString::new(dst).unwrap();
    assert!(mount_fs("tmpfs", dst, "tmpfs", 15, "size=64k"));
    let before = fs::metadata(dst).unwrap().dev();
    std::thread::scope(|scope| {
        scope.spawn(|| {
            isolate_workspace(&c).unwrap();
            assert_ne!(fs::metadata(dst).unwrap().dev(), before);
            isolate_workspace(&c).unwrap();
        }).join().unwrap();
    });
    assert_eq!(fs::metadata(dst).unwrap().dev(), before);
    assert_eq!(unsafe { umount(c.as_ptr()) }, 0);
    fs::remove_dir(path).unwrap();
}

// tmpfs size is a ceiling. It allocates no pages until writes arrive.
fn workspace_size(free:u64)->Option<u64>{crate::memory::ceiling(free,0)}
#[test]
fn workspace_keeps_recovery_alive(){
    assert_eq!(workspace_size(8<<30),Some(7<<30));
    assert_eq!(workspace_size(2<<30),Some(1<<30));
    assert_eq!(workspace_size(700<<20),None);
}
fn workspace(user:&str,profile:u32)->io::Result<fedora::Identity>{
    let (uid,gid)=user.split_once(':').ok_or_else(denied)?;
    let uid=uid.parse::<u32>().map_err(|_|denied())?;
    let gid=gid.parse::<u32>().map_err(|_|denied())?;
    check((1000..65534).contains(&uid)&&gid>0)?;
    let base="/run/serial-work";
    if !Path::new(base).exists(){fs::create_dir(base)?;}
    // New private mount for each connection. It dies with the worker.
    unsafe extern "C" {fn chown(path:*const c_char,uid:u32,gid:u32)->i32;}
    isolate_workspace(c"/system")?;
    let budget=(if profile==0{workspace_size(available())}else{crate::memory::ceiling(available(),profile)}).ok_or_else(denied)?;
    check(mount_fs("tmpfs",base,"tmpfs",14,&format!("mode=0700,size={budget},nr_inodes=32768,noswap")))?;
    let home=CString::new(base).unwrap();
    check(unsafe{chown(home.as_ptr(),uid,gid)}==0)?;
    Ok(fedora::Identity{uid,gid,home})
}
fn enter(id: &fedora::Identity) -> io::Result<File> {
    unsafe extern "C" {
        fn chroot(p: *const c_char) -> i32;
        fn chdir(p: *const c_char) -> i32;
        fn setgroups(n: usize, g: *const u32) -> i32;
        fn setgid(g: u32) -> i32;
        fn setuid(u: u32) -> i32;
    }
    check(unsafe {
        super::prctl(38, 1, 0, 0, 0) == 0
            && chroot(id.home.as_ptr()) == 0
            && chdir(c"/".as_ptr()) == 0
            && setgroups(0, std::ptr::null()) == 0
            && setgid(id.gid) == 0
            && setuid(id.uid) == 0
    })?;
    File::open("/")
}

fn edit(input: &mut Vec<u8>, c: u8) -> io::Result<Option<String>> {
    match c {
        4 => return Ok(Some("exit".into())),
        b'\r' | b'\n' => {
            return Ok(Some(
                String::from_utf8(std::mem::take(input)).map_err(|_| denied())?,
            ))
        }
        8 | 127 => {
            input.pop();
        }
        32..=126 | 128..=255 if input.len() < 512 => input.push(c),
        _ => return Err(denied()),
    }
    Ok(None)
}
fn line(home: &File, dir: &mut String, command: &str, peer: Option<&UnixDatagram>) -> String {
    let text=command.trim();
    let mut out=if let Some((ipc,code))=peer.zip(diag::command(text)) {
        diag::query(ipc,code).unwrap_or_else(|_|"Diagnostics timed out".into())
    } else {
        crate::console::builtin(home, dir, text).unwrap_or_else(|_| "Denied. Type help.".into())
    };
    if text=="help" && peer.is_some(){out.push_str("\nRead only: diag  wifi  power  cpu  usb  log");}
    format!("{}\r\n", out.replace('\n', "\r\n"))
}
pub fn worker(mode: &str, user: &str) -> io::Result<()> {
    // An orphan also has PPID 1. Require a socketpair actually created
    // by recovery PID 1 before opening either the ACM or FunctionFS node.
    unsafe extern "C" {
        fn getsockopt(fd: i32, level: i32, option: i32, out: *mut u32, len: *mut u32) -> i32;
    }
    let mut credentials = [0; 3]; // struct ucred (pid, uid, gid)
    let mut len = 12;
    check(
        (qualified() || (matches!(mode, "adb" | "serial" | "ram-sideload") && local_transport()))
            && unsafe { super::getppid() } == 1
            && unsafe { getsockopt(0, 1, 17, credentials.as_mut_ptr(), &mut len) } == 0
            && len == 12
            && credentials[..2] == [1, 0]
            && matches!(mode, "adb" | "sideload" | "serial" | "composite" | "ram-sideload"),
    )?;
    let id = if matches!(mode,"serial"|"ram-sideload") {workspace(user,0)?} else {fedora::account_at(user, Path::new(ROOT))?};
    if matches!(mode,"serial"|"composite") {
        let peer = unsafe { UnixDatagram::from_raw_fd(0) };
        peer.set_read_timeout(Some(Duration::from_secs(4)))?;
        check(super::run(
            "/bin/stty",
            &[
                "-F",
                "/dev/ttyGS0",
                "raw",
                "-echo",
                "clocal",
                "min",
                "1",
                "time",
                "0",
            ],
        ))?;
        let mut tty = File::options().read(true).write(true).open("/dev/ttyGS0")?;
        let root = enter(&id)?;
        let mut dir = String::new();
        let mut input = Vec::new();
        let mut session=tools::Session::default();
        let mut editor=crate::client::Editor::default();
        tty.write_all(if mode=="serial" {b"Uke Recovery Rust shell | RAM only | help\r\n$ "} else {b"Uke Recovery - help\r\n$ "})?;
        loop {
            let mut byte = [0];
            tty.read_exact(&mut byte)?;
            if mode=="serial" && editor.key(byte[0],&mut input,&mut tty)? {continue}
            if let Some(s) = edit(&mut input, byte[0])? {
                if s == "exit" {
                    return Ok(());
                }
                let answer=if mode=="serial" {
                    if s.trim().is_empty(){ continue }
                    editor.save(&s);
                    tools::run(&root,&mut dir,&s,&peer,&mut session).replace('\n',"\r\n")+"\r\n"
                }else{line(&root,&mut dir,&s,None)};
                tty.write_all(answer.as_bytes())?;
                tty.write_all(b"$ ")?;
            }
        }
    }
    let keys = if mode=="ram-sideload" {vec![]}else{keyring(id.uid)?.into_iter().map(|(_, k)| k).collect()};
    let mut ep = File::options()
        .read(true)
        .write(true)
        .open("/dev/adb/ep0")?;
    ep.write_all(&adb::descriptors())?;
    let mut strings = Vec::new();
    for n in [2_u32, 22, 1, 1] {
        strings.extend(n.to_le_bytes());
    }
    strings.extend(b"\x09\x04ADB\0");
    ep.write_all(&strings)?;
    let input = File::open("/dev/adb/ep1")?;
    let output = File::options().write(true).open("/dev/adb/ep2")?;
    let ipc = unsafe { UnixDatagram::from_raw_fd(0) };
    let stage = unsafe { File::from_raw_fd(1) };
    let root = enter(&id)?;
    loop {
        let mut msg = [0; 12];
        ep.read_exact(&mut msg)?;
        if msg[8] == 2 {
            break;
        }
        check(!matches!(msg[8], 1 | 3))?;
    }
    std::thread::spawn(move || {
        let mut msg = [0; 12];
        while ep.read_exact(&mut msg).is_ok() {
            if matches!(msg[8], 1 | 3) {
                break;
            }
        }
        std::process::exit(1)
    });
    adb::run(input, output, ipc, keys, matches!(mode,"sideload"|"ram-sideload"), stage, root)
}

fn properties() -> String {
    let first = |dir: &str, field: &str| {
        fs::read_dir(dir)
            .ok()
            .and_then(|d| {
                d.flatten()
                    .map(|e| read(e.path().join(field)))
                    .find(|v| !v.is_empty())
            })
            .unwrap_or_default()
    };
    let udc = "/sys/class/udc";
    let role = first("/sys/class/usb_role", "role");
    let power = "/sys/class/power_supply/qcom-battmgr-usb";
    let mut kind = read(format!("{power}/usb_type"));
    if let Some(active) = kind
        .split_once('[')
        .and_then(|(_, s)| s.split_once(']'))
        .map(|(s, _)| s.to_string())
    {
        kind = active;
    }
    if kind.is_empty() {
        kind = read(format!("{power}/type"));
    }
    let measure = |field: &str| {
        read(format!("{power}/{field}"))
            .parse::<i64>()
            .ok()
            .map(|x| x as f64 / 1_000_000.)
    };
    let watts = match (measure("voltage_now"), measure("current_now")) {
        (Some(v), Some(i)) => format!("{v:.1} V · {i:.2} A · {:.1} W", (v * i).abs()),
        _ => String::new(),
    };
    let external = crate::reset::media()
        .filter(|d| crate::repair::external_device(d))
        .unwrap_or_default();
    [
        role,
        first(udc, "state"),
        first(udc, "current_speed"),
        first(udc, "maximum_speed"),
        kind,
        watts,
        external,
    ]
    .map(|s| if s.is_empty() { "—".into() } else { s })
    .join("\n")
}
fn staged(expected: Option<&str>) -> io::Result<String> {
    vault(false)?;
    let dir = Path::new(DATA).join("downloads");
    private(&dir, false)?;
    let mut listing = String::new();
    let mut files = vec![];
    for name in ["sideload.zip.asc", "sideload.zip"] {
        let p = dir.join(name);
        if !p.try_exists()? {
            continue;
        }
        let m = p.symlink_metadata()?;
        check(m.is_file() && m.uid() == 0 && m.nlink() == 1 && m.mode() & 0o777 == 0o600)?;
        listing.push_str(&format!(
            "{name} · {} B\t{}:{}:{}\n",
            m.len(),
            m.dev(),
            m.ino(),
            m.ctime()
        ));
        files.push(p);
    }
    if let Some(value) = expected {
        check(!listing.is_empty() && listing == value)?;
        for path in files {
            fs::remove_file(path)?;
        }
        File::open(dir)?.sync_all()?;
        return Ok("ok".into());
    }
    Ok(listing)
}

pub(super) fn serial_peer(b:&Backend,pid:u32)->bool{
    owner(b).is_some() && b.serial.as_ref().is_some_and(|s|
        s.workers.len()==1 && s.workers[0].id()==pid)
}
pub(super) fn owner(b:&Backend)->Option<u32>{
    b.serial.as_ref().filter(|s| !s.pending())?.channel.as_ref().filter(|c|c.serial).map(|c|c.uid)
}
fn command(b: &mut Backend, op: i32, expected: &str) -> io::Result<String> {
    if matches!(op,17|18){return Ok(crate::toolbox::command(b,expected,op==18))}
    if op==15{return Ok(crate::restart::check(b,expected))}
    if op==16{crate::restart::commit(b,expected);return Ok("error: restart failed".into())}
    if op==12{return crate::control::receive(b)}
    if op==13{return crate::control::respond(b,expected)}
    if op==14 && (owner(b).is_some()||b.network_owner.is_some()){
        return diag::command(expected).and_then(diag::report).ok_or_else(denied)
    }
    if op == 0 {
        return Ok(properties());
    }
    check(std::process::id() == 1 && b.touched)?;
    if matches!(op,9..=11) {
        let ch=b.serial.as_mut().and_then(|s|s.channel.as_mut()).ok_or_else(denied)?;
        check(b.network_active && b.network_owner.is_some_and(|(uid,_)|uid==ch.uid))?;
        let (_,hash,at)=ch.pair.as_ref().ok_or_else(denied)?;
        check(at.elapsed()<Duration::from_secs(120))?;
        if op==9{return Ok(hash.clone())}
        check(expected==hash)?;
        let (line,_,_)=ch.pair.take().ok_or_else(denied)?;
        return Ok(if op==10 {line}else{String::new()});
    }
    if let Some(ch) = b.adb.as_mut().or(b.session.as_mut()).and_then(|s| s.channel.as_mut()) {
        ch.update()?;
        match op {
            1 => {
                return Ok(ch
                    .pending
                    .as_ref()
                    .map(adb::fingerprint)
                    .unwrap_or_else(|| ch.status.clone()))
            }
            2..=4 => {
                ch.approval(op, expected)?;
                return Ok("ok".into());
            }
            _ => return Err(denied()),
        }
    }
    check(b.session.is_none() && b.authenticated() && matches!(op, 5..=8))?;
    let name = b.file_user.clone().ok_or_else(denied)?;
    let restore = matches!(op, 6 | 8) && !b.file_rw;
    if matches!(op, 6 | 8) {
        check(crate::files::mode(b, true) == 0)?
    }
    let result = manage(&name, op, expected);
    if restore && crate::files::mode(b, false) != 0 {
        b.logout();
        return Err(denied());
    }
    result
}

fn manage(name: &str, op: i32, expected: &str) -> io::Result<String> {
    let id = fedora::account_at(name, Path::new(ROOT))?;
    if matches!(op, 7 | 8) {
        return match staged((op == 8).then_some(expected)) {
            Err(e) if op == 7 && e.kind() == io::ErrorKind::NotFound => Ok(String::new()),
            result => result,
        };
    }
    let keys = match keyring(id.uid) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => vec![],
        r => r?,
    };
    if op == 5 {
        return Ok(keys
            .iter()
            .map(|(_, k)| adb::fingerprint(k))
            .collect::<Vec<_>>()
            .join("\n"));
    }
    check(expected.len() == 64)?;
    let (path, _) = keys
        .iter()
        .find(|(_, k)| adb::fingerprint(k) == expected)
        .ok_or_else(denied)?;
    fs::remove_file(path)?;
    File::open(vault(false)?)?.sync_all()?;
    Ok("ok".into())
}
#[no_mangle]
extern "C" fn usb_command(
    b: &mut Backend,
    op: i32,
    expected: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    if out.is_null() || expected.is_null() {
        return 1;
    }
    let Ok(s) = unsafe { CStr::from_ptr(expected) }.to_str() else {
        return 1;
    };
    let Ok(text) = command(b, op, s) else {
        return 1;
    };
    let Ok(v) = CString::new(text) else { return 1 };
    let len = v.as_bytes_with_nul().len();
    if len > cap {
        return 1;
    }
    unsafe { std::ptr::copy_nonoverlapping(v.as_ptr(), out, len) };
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn usb_consent_is_short_lived_and_mode_specific() {
        let now = Instant::now();
        let mut ticket = Some((82,now));
        assert!(!consent(ticket,80,now));
        assert!(!consent(ticket,82,now+Duration::from_secs(120)));
        assert!(consent(ticket.take(),82,now));
        assert!(!consent(ticket.take(),82,now));
        for mode in [12,13,59,81,83,84] {assert!(!consent(Some((mode,now)),mode,now));}
        assert!(!local_transport());
    }
    #[test]
    fn blocked() {
        assert!(!qualified());
        for mode in [12, 13, 59, 80, 81, 82, 83, 84] {
            assert!(Session::start("/dev/null", mode, "a", false).is_err());
        }
        let mut b = Backend::default();
        for op in 1..=8 {
            assert!(command(&mut b, op, "").is_err());
        }
    }
    #[test]
    fn pending_is_bound_to_displayed_key_and_consumed_once() {
        let (ipc, peer) = UnixDatagram::pair().unwrap();
        ipc.set_nonblocking(true).unwrap();
        let mut ch = Channel {
            serial: false, pair:None,
            ipc,
            uid: 1000,
            pending: None,
            status: "waiting".into(),
            stage: None,
            sideload: false,
        };
        let mut k = [0u8; 524];
        k[0] = 64;
        k[8] = 1;
        k[263] = 128;
        k[520..].copy_from_slice(&65537u32.to_le_bytes());
        peer.send(&k).unwrap();
        ch.update().unwrap();
        assert!(ch.approval(2, "stale").is_err());
        ch.approval(2, &adb::fingerprint(&k)).unwrap();
        assert!(ch.approval(2, &adb::fingerprint(&k)).is_err());
        let mut a = [0; 1];
        peer.recv(&mut a).unwrap();
        assert_eq!(&a, b"Y");
    }
    #[test]
    fn serial_does_not_forward_control_sequences() {
        let mut bytes = vec![];
        assert!(edit(&mut bytes, 27).is_err());
        for b in b"id" {
            edit(&mut bytes, *b).unwrap();
        }
        assert_eq!(edit(&mut bytes, 13).unwrap().as_deref(), Some("id"));
        assert!(bytes.is_empty());
    }
}
// Receive-only reset transport. No block or filesystem function is linked.
pub struct Receiver;
impl Receiver {
    pub fn bind() -> io::Result<Self> {
        let controllers = fs::read_dir("/sys/class/udc")?.collect::<Result<Vec<_>, _>>()?;
        if controllers.len() != 1 {
            return Err(io::ErrorKind::NotConnected.into());
        }
        let g = Path::new(BASE);
        fs::create_dir(g)?;
        let guard = Self;
        configure_usb(g)?;
        fs::create_dir(g.join("strings/0x409"))?;
        fs::write(g.join("strings/0x409/product"), super::preferences::model())?;
        fs::write(g.join("strings/0x409/manufacturer"), "Xiaomi")?;
        fs::create_dir(g.join("configs/c.1"))?;
        fs::create_dir(g.join("functions/acm.reset"))?;
        symlink(g.join("functions/acm.reset"), g.join("configs/c.1/reset"))?;
        fs::write(g.join("UDC"), controllers[0].file_name().as_encoded_bytes())?;
        Ok(guard)
    }
    pub fn input(&self) -> io::Result<fs::File> {
        if !super::run(
            "/bin/stty",
            &[
                "-F",
                "/dev/ttyGS0",
                "raw",
                "-echo",
                "clocal",
                "min",
                "0",
                "time",
                "250",
            ],
        ) {
            return Err(io::ErrorKind::NotConnected.into());
        }
        fs::File::open("/dev/ttyGS0")
    }
}
impl Drop for Receiver {
    fn drop(&mut self) {
        let g = Path::new(BASE);
        let _ = fs::write(g.join("UDC"), "\n");
        let _ = fs::remove_file(g.join("configs/c.1/reset"));
        let _ = fs::remove_dir(g.join("functions/acm.reset"));
        let _ = fs::remove_dir(g.join("configs/c.1"));
        let _ = fs::remove_dir(g.join("strings/0x409"));
        let _ = fs::remove_dir(g);
    }
}
fn ram_stage(f:&File)->io::Result<bool>{
    unsafe extern "C"{fn fstatfs(fd:i32,buf:*mut u64)->i32;}
    let mut st=[0u64;32];
    check(unsafe{fstatfs(f.as_raw_fd(),st.as_mut_ptr())}==0)?;
    Ok(st[0]==0x01021994)
}

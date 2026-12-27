// SPDX-License-Identifier: MIT
//! A runtime lives outside the Android ramdisk, in space reserved by a
//! versioned Uke first stage. The Android header, pinned zstd archive, UFS
//! selection and the final MiB are never in the write range.
use super::{
    compose::{self, CAPACITY, PAGE, RUNTIME},
    deploy, firmware, probes, runtime_boot,
    runtime_rpm::{self, Version},
};
use std::{
    fs::{self, File},
    io::{self, Read, Seek, SeekFrom},
    os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt},
    path::Path,
    process::{Command, Stdio},
};

const START: usize = 48 << 20;
const END: usize = CAPACITY - (1 << 20);
const READY: &[u8; 16] = b"UKE-RUNTIME-OK1\0";
const PENDING: &[u8; 16] = b"UKE-RUNTIME-WIP\0";
const LABELS: [&str; 2] = ["recovery_a", "recovery_b"];
const LOCK: &str = "/var/lib/senemos/kernel-update/lock";
fn need(ok: bool, s: &'static str) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::Error::other(s))
    }
}

fn installed_field(tag: &str) -> io::Result<Vec<u8>> {
    let mut query = Command::new("/usr/bin/rpm")
        .env_clear()
        .env("LC_ALL", "C")
        .args(["-q", "--qf", tag, "uke-recoveryctl.aarch64"])
        .stdout(Stdio::piped())
        .spawn()?;
    let binary = Command::new("/usr/bin/base64")
        .env_clear()
        .arg("-d")
        .stdin(query.stdout.take().unwrap())
        .output();
    need(query.wait()?.success(), "RPM header unavailable")?;
    let binary = binary?;
    need(binary.status.success(), "Invalid RPM field")?;
    Ok(binary.stdout)
}

pub(super) struct Runtime {
    header: Vec<u8>,
    signature: Vec<u8>,
    pub(super) data: Vec<u8>,
    pub(super) version: Version,
}
impl Runtime {
    fn signed(header: Vec<u8>, signature: Vec<u8>, data: Vec<u8>) -> io::Result<Self> {
        let version = runtime_rpm::check(&header, &signature, &data)?;
        let r = Self {
            header,
            signature,
            data,
            version,
        };
        lengths(&r.page(READY))?;
        Ok(r)
    }
    fn installed() -> io::Result<Self> {
        let path = Path::new(RUNTIME);
        let m = path.symlink_metadata()?;
        need(
            m.is_file() && m.uid() == 0 && m.mode() & 0o022 == 0 && m.len() < (END - START) as u64,
            "Invalid installed runtime",
        )?;
        let r = Self::signed(
            installed_field("%{HEADERIMMUTABLE:base64}")?,
            installed_field("%{RSAHEADER:base64}")?,
            fs::read(path)?,
        )?;
        need(
            r.version == runtime_rpm::version(super::VERSION)?,
            "Recovery transaction changed",
        )?;
        Ok(r)
    }
    fn page(&self, state: &[u8; 16]) -> [u8; PAGE] {
        let mut p = [0; PAGE];
        p[..16].copy_from_slice(state);
        for (n, field) in
            p[16..28]
                .chunks_exact_mut(4)
                .zip([&self.header, &self.signature, &self.data])
        {
            n.copy_from_slice(&(field.len() as u32).to_le_bytes());
        }
        p
    }
    fn bytes(&self) -> usize {
        PAGE + self.header.len() + self.signature.len() + self.data.len()
    }
    pub(super) fn same(&self, other: &Self) -> bool {
        self.header == other.header && self.signature == other.signature && self.data == other.data
    }
}
fn lengths(p: &[u8; PAGE]) -> io::Result<[usize; 3]> {
    let [h, s, d] =
        [16, 20, 24].map(|n| u32::from_le_bytes(p[n..n + 4].try_into().unwrap()) as usize);
    need(
        (32..=512 * 1024).contains(&h)
            && (32..=287).contains(&s)
            && d > 0
            && PAGE + h + s + d <= END - START
            && p[28..].iter().all(|x| *x == 0),
        "Invalid runtime lengths",
    )?;
    Ok([h, s, d])
}
fn page(f: &File) -> io::Result<[u8; PAGE]> {
    let mut p = [0; PAGE];
    f.read_exact_at(&mut p, START as u64)?;
    Ok(p)
}
fn load(f: &File, p: &[u8; PAGE]) -> io::Result<Runtime> {
    let [h, s, d] = lengths(p)?;
    let mut offset = (START + PAGE) as u64;
    let mut next = |n| -> io::Result<Vec<u8>> {
        let mut bytes = vec![0; n];
        f.read_exact_at(&mut bytes, offset)?;
        offset += n as u64;
        Ok(bytes)
    };
    Runtime::signed(next(h)?, next(s)?, next(d)?)
}
fn size(f: &File) -> io::Result<()> {
    let mut file = f;
    let actual = file.seek(SeekFrom::End(0))?;
    file.rewind()?;
    need(actual == CAPACITY as u64, "Wrong Recovery capacity")
}
pub(super) fn boot_payload(index: usize) -> io::Result<Option<Runtime>> {
    let f = probes::block(LABELS[index])?;
    size(&f)?;
    let p = page(&f)?;
    if p == [0; PAGE] {
        return Ok(None);
    }
    need(p.starts_with(READY), "Runtime is not committed")?;
    let r = load(&f, &p)?;
    need(
        r.version >= runtime_rpm::version(super::VERSION)?,
        "Runtime older than boot stage",
    )?;
    Ok(Some(r))
}
fn zeros(f: &File, start: usize, end: usize) -> io::Result<()> {
    let mut b = vec![0; 1 << 20];
    let mut at = start;
    while at < end {
        let n = (end - at).min(b.len());
        f.read_exact_at(&mut b[..n], at as u64)?;
        need(
            b[..n].iter().all(|&x| x == 0),
            "Foreign data in Recovery padding",
        )?;
        at += n;
    }
    Ok(())
}

// Check each existing boot chain in isolation. The two releases may differ.
// Neither kernel is compared with the incoming Recovery package.
fn base(mut boot: &File, mut recovery: &File) -> io::Result<Option<Version>> {
    size(recovery)?;
    boot.rewind()?;
    let mut hdr = [0; PAGE];
    boot.read_exact(&mut hdr)?;
    let bytes = probes::kernel_len(&hdr)?;
    let pin = deploy::kernel_record(boot.take(bytes))?;
    need(PAGE + pin.0 as usize <= START, "No reserved runtime space")?;
    let archive = deploy::recovery_archive(&mut recovery)?;
    need(
        deploy::archive_digest(&archive)? == pin,
        "Damaged Recovery boot archive",
    )?;
    let uncompressed = compose::unzstd(&archive)?;
    runtime_boot::base_marker(&uncompressed)
}
#[derive(Clone, Copy, PartialEq, Debug)]
enum Plan {
    Current,
    Write,
    Resume,
}
fn inspect(f: &File, length: usize, r: &Runtime) -> io::Result<Plan> {
    need(length <= START, "Archive overlaps runtime")?;
    zeros(f, length, START)?;
    zeros(f, END, CAPACITY)?;
    let p = page(f)?;
    if p == [0; PAGE] {
        zeros(f, START + PAGE, END)?;
        return Ok(Plan::Write);
    }
    if p.starts_with(PENDING) {
        lengths(&p)?;
        return Ok(Plan::Resume);
    }
    need(p.starts_with(READY), "Unrecognized Recovery extension")?;
    let old = load(f, &p)?;
    zeros(f, START + old.bytes(), END)?;
    need(old.version <= r.version, "Recovery downgrade refused")?;
    if old.same(r) {
        return Ok(Plan::Current);
    }
    need(
        old.version != r.version,
        "Conflicting build of this Recovery version",
    )?;
    Ok(Plan::Write)
}
fn put(f: &File, r: &Runtime) -> io::Result<()> {
    let start = START as u64;
    let pending = r.page(PENDING);
    f.write_all_at(&pending, start)?;
    f.sync_all()?;
    need(page(f)? == pending, "Pending record readback failed")?;
    let mut at = START + PAGE;
    for bytes in [&r.header, &r.signature, &r.data] {
        f.write_all_at(bytes, at as u64)?;
        at += bytes.len();
    }
    // Clear stale bytes of a larger previous update, skipping empty blocks.
    let zeros = vec![0; 1 << 20];
    let mut buf = vec![0; zeros.len()];
    while at < END {
        let n = (END - at).min(buf.len());
        f.read_exact_at(&mut buf[..n], at as u64)?;
        if buf[..n] != zeros[..n] {
            f.write_all_at(&zeros[..n], at as u64)?
        }
        at += n;
    }
    f.sync_all()?;
    need(
        page(f)? == pending && load(f, &pending)?.same(r),
        "Runtime readback failed",
    )?;
    f.write_all_at(&r.page(READY), start)?;
    f.sync_all()?;
    need(page(f)? == r.page(READY), "Commit readback failed")
}
fn operate(
    files: [&File; 2],
    lengths: [usize; 2],
    current: usize,
    r: &Runtime,
    apply: bool,
) -> io::Result<()> {
    let plans = [
        inspect(files[0], lengths[0], r)?,
        inspect(files[1], lengths[1], r)?,
    ];
    for i in 0..2 {
        println!("{}={:?}", LABELS[i], plans[i]);
    }
    if !apply || plans == [Plan::Current; 2] {
        if apply {
            println!("recovery_pair=synchronized");
        }
        return Ok(());
    }
    // Claim both before changing either, including when resuming a write.
    let writers = [open_writer(files[0])?, open_writer(files[1])?];
    for i in [1 - current, current] {
        if plans[i] == Plan::Current {
            continue;
        }
        let writer = &writers[i];
        need(
            inspect(writer, lengths[i], r)? == plans[i],
            "Recovery changed before write",
        )?;
        put(writer, r)?;
        need(
            inspect(writer, lengths[i], r)? == Plan::Current,
            "Final verification failed",
        )?;
        println!("{}=verified", LABELS[i]);
    }
    println!("recovery_pair=synchronized");
    Ok(())
}
fn open_writer(f: &File) -> io::Result<File> {
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::FileTypeExt;
    let m = f.metadata()?;
    let path = format!("/proc/self/fd/{}", f.as_raw_fd());
    let mut opts = File::options();
    opts.read(true).write(true);
    if !cfg!(test) || m.file_type().is_block_device() {
        need(m.file_type().is_block_device(), "Expected a block device")?;
        opts.custom_flags(128); // O_EXCL on Linux block devices
    }
    let writer = opts.open(path)?;
    let w = writer.metadata()?;
    need(
        (w.dev(), w.ino(), w.rdev()) == (m.dev(), m.ino(), m.rdev()),
        "Device identity changed",
    )?;
    size(&writer)?;
    Ok(writer)
}
pub(super) fn update(op: &str, slot: impl FnOnce() -> io::Result<i32>) -> io::Result<()> {
    let auto = op == "--recovery-sync";
    let apply = op != "--recovery-plan";
    let lock = File::open(LOCK)?;
    need(
        lock.metadata()?.uid() == 0
            && lock.metadata()?.is_file()
            && Path::new(LOCK).canonicalize()? == Path::new(LOCK),
        "Untrusted kernel lock",
    )?;
    if !protect_slots(&lock, auto)? {
        return Ok(());
    }
    let slot = slot()?;
    need(matches!(slot, 1 | 2), "Unproven boot slot")?;
    let parts = [probes::block(LABELS[0])?, probes::block(LABELS[1])?];
    need(
        parts[0].metadata()?.rdev() != parts[1].metadata()?.rdev(),
        "Duplicate Recovery partition",
    )?;
    let mut lengths = [0; 2];
    let mut ready = true;
    for i in 0..2 {
        let boot = probes::block(["boot_a", "boot_b"][i])?;
        let Some(v) = base(&boot, &parts[i])? else {
            println!("{}=bootstrap_required", LABELS[i]);
            ready = false;
            continue;
        };
        println!("{}_base={}.{}.{}", LABELS[i], v[0], v[1], v[2]);
        need(
            v <= runtime_rpm::version(super::VERSION)?,
            "Embedded Recovery is newer",
        )?;
        let mut len = [0; 4];
        parts[i].read_exact_at(&mut len, 12)?;
        lengths[i] = PAGE + u32::from_le_bytes(len) as usize;
    }
    if !ready {
        println!("recovery_pair=pending_bootstrap");
        return need(
            auto || !apply,
            "Install the runtime-capable first stage once on both slots",
        );
    }
    if !ready_to_write(firmware::guards(), auto)? {
        return Ok(());
    }
    let runtime = Runtime::installed()?;
    runtime_boot::validate(&runtime)?;
    println!("recovery_target={}", super::VERSION);
    operate(
        [&parts[0], &parts[1]],
        lengths,
        slot as usize - 1,
        &runtime,
        apply,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn envelope_size_and_unknown_state() {
        assert!(lengths(&[0; PAGE]).is_err());
        let mut p = [0; PAGE];
        p[..16].copy_from_slice(READY);
        for (k, n) in [256u32, 287, 4096].into_iter().enumerate() {
            p[16 + 4 * k..20 + 4 * k].copy_from_slice(&n.to_le_bytes())
        }
        assert!(lengths(&p).is_ok());
        p[1024] = 1;
        assert!(lengths(&p).is_err());
        p[1024] = 0;
        p[24..28].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(lengths(&p).is_err());
    }
    // Point this test at the public header, signature and runtime extracted
    // from a real signed COPR build. All outputs are fresh sparse files.
    #[test]
    #[ignore]
    fn signed_pair_and_interrupted_sync() {
        let dir = std::env::var_os("UKE_SIGNED_FIXTURE").unwrap();
        let dir = Path::new(&dir);
        let input = |name| fs::read(dir.join(name)).unwrap();
        let mut r = Runtime::signed(
            input("HEADERIMMUTABLE"),
            input("RSAHEADER"),
            input("runtime.cpio.zst"),
        )
        .unwrap();
        runtime_boot::validate(&r).unwrap();
        runtime_boot::extract_fixture(&r, &dir.join("tree"));
        let check = |r: &Runtime| runtime_rpm::check(&r.header, &r.signature, &r.data);
        r.header[87] ^= 1;
        assert!(check(&r).is_err());
        r.header[87] ^= 1;
        r.signature[50] ^= 1;
        assert!(check(&r).is_err());
        r.signature[50] ^= 1;
        r.data[1024] ^= 1;
        assert!(check(&r).is_err());
        r.data[1024] ^= 1;
        let partition = |s: &str| {
            let f = File::options()
                .create_new(true)
                .read(true)
                .write(true)
                .open(dir.join(s))
                .unwrap();
            f.set_len(CAPACITY as u64).unwrap();
            f.write_all_at(s.as_bytes(), 0).unwrap();
            f
        };
        let a = partition("recovery_a");
        let b = partition("recovery_b");
        let sync = |write| operate([&a, &b], [PAGE, PAGE], 1, &r, write);
        b.write_all_at(b"foreign", END as u64).unwrap();
        assert!(sync(true).is_err());
        assert_eq!(page(&a).unwrap(), [0; PAGE]);
        b.write_all_at(&[0; 7], END as u64).unwrap();
        sync(false).unwrap();
        assert_eq!(page(&a).unwrap(), [0; PAGE]);
        a.write_all_at(&r.page(PENDING), START as u64).unwrap();
        a.write_all_at(&r.header, (START + PAGE) as u64).unwrap();
        assert_eq!(inspect(&a, PAGE, &r).unwrap(), Plan::Resume);
        sync(true).unwrap();
        let stamp = || {
            [
                a.metadata().unwrap().modified().unwrap(),
                b.metadata().unwrap().modified().unwrap(),
            ]
        };
        let before = stamp();
        sync(true).unwrap();
        assert_eq!(stamp(), before);
        for (i, f) in [&a, &b].iter().enumerate() {
            assert!(load(f, &page(f).unwrap()).unwrap().same(&r));
            let mut buf = [0; 10];
            f.read_exact_at(&mut buf, 0).unwrap();
            assert_eq!(buf, LABELS[i].as_bytes());
        }
        b.write_all_at(&[0; 64], (START + PAGE) as u64).unwrap();
        assert!(sync(true).is_err());
        assert!(load(&a, &page(&a).unwrap()).unwrap().same(&r));
    }
    #[test]
    #[ignore]
    fn pinned_carrier_capability() {
        let dir = std::env::var_os("UKE_BASE_FIXTURE").unwrap();
        let dir = Path::new(&dir);
        let b = File::open(dir.join("boot.img")).unwrap();
        let r = File::open(dir.join("recovery.img")).unwrap();
        let expected = std::env::var("UKE_BASE_VERSION")
            .ok()
            .map(|v| runtime_rpm::version(&v).unwrap());
        assert_eq!(base(&b, &r).unwrap(), expected);
    }
}

// deploy::command holds the exclusive Recovery directory lock. Kernel
// staging needs LOCK_EX on the kernel lock, while ukectl status, including
// the transaction guard, opens its own descriptor and needs LOCK_SH.
fn protect_slots(lock: &File, auto: bool) -> io::Result<bool> {
    acquire(lock.try_lock_shared(), auto, "boot_update")
}

pub(super) fn acquire(
    result: Result<(), fs::TryLockError>,
    auto: bool,
    reason: &'static str,
) -> io::Result<bool> {
    ready_to_write(
        result.map_err(|error| match error {
            fs::TryLockError::WouldBlock => io::Error::new(io::ErrorKind::WouldBlock, reason),
            fs::TryLockError::Error(error) => error,
        }),
        auto,
    )
}

fn ready_to_write(result: io::Result<()>, auto: bool) -> io::Result<bool> {
    match result {
        Ok(()) => Ok(true),
        Err(error) if auto && error.kind() == io::ErrorKind::WouldBlock => {
            println!("recovery_pair=deferred reason={error}");
            Ok(false)
        }
        Err(error) => Err(error),
    }
}

#[test]
fn auto_sync_only_defers_when_busy() {
    for auto in [true, false] {
        let denied = fs::TryLockError::Error(io::ErrorKind::PermissionDenied.into());
        assert_eq!(
            acquire(Err(denied), auto, "busy").unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );
        assert!(ready_to_write(Err(io::Error::other("invalid status")), auto).is_err());
        assert!(ready_to_write(Ok(()), auto).unwrap());
    }
    assert!(!ready_to_write(Err(io::ErrorKind::WouldBlock.into()), true).unwrap());
    assert!(ready_to_write(Err(io::ErrorKind::WouldBlock.into()), false).is_err());
}

#[test]
fn allows_slot_inspection_and_excludes_staging() {
    let dir = std::env::temp_dir().join(format!("uke-slot-lock-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    let open = || File::open(&dir).unwrap();
    let (sync, status, stage) = (open(), open(), open());
    assert!(protect_slots(&sync, false).unwrap());
    status.try_lock_shared().unwrap();
    assert!(stage.try_lock().is_err());
    drop(status);
    assert!(stage.try_lock().is_err());
    drop(sync);
    stage.try_lock().unwrap();
    assert!(protect_slots(&open(), false).is_err());
    assert!(!protect_slots(&open(), true).unwrap());
    fs::remove_dir(dir).unwrap();
}

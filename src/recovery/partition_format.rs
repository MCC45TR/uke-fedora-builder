// SPDX-License-Identifier: MIT
//! Build a small ext4 filesystem on an anonymous file. e2fsprogs never
//! receives the USB fd or its path. The writer retains the whole-disk claim.
use super::*;
use std::{
    os::fd::FromRawFd,
    process::{Command, Stdio},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    thread::{self, JoinHandle},
};
unsafe extern "C" {
    fn memfd_create(name: *const std::ffi::c_char, flags: u32) -> i32;
    fn fcntl(fd: i32, cmd: i32, ...) -> i32;
}

pub(super) fn fits(len: u64) -> bool {
    (32 * MIB..=256 * MIB).contains(&len) && len % MIB == 0
}

fn helper(file: &File, program: &str, args: &[&str]) -> Result<()> {
    let mut task = Command::new(program)
        .env_clear()
        .env("PATH", "/bin")
        .args(args)
        .arg("/proc/self/fd/0")
        .stdin(Stdio::from(file.try_clone()?))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(30) {
        if let Some(exit) = task.try_wait()? {
            return check(exit.success(), "ext4 image preparation or check failed");
        }
        thread::sleep(Duration::from_millis(50));
    }
    let _ = task.kill();
    let _ = task.wait();
    Err(io::ErrorKind::TimedOut.into())
}
fn image(len: u64) -> Result<File> {
    check(fits(len), "Unsupported format size")?;
    let available = fs::read_to_string("/proc/meminfo")?
        .lines()
        .find_map(|s| {
            s.strip_prefix("MemAvailable:")?
                .split_whitespace()
                .next()?
                .parse::<u64>()
                .ok()
        })
        .unwrap_or(0);
    check(
        available >= (len + 512 * MIB) / 1024,
        "Insufficient memory for ext4 staging",
    )?;
    // MFD_CLOEXEC | MFD_ALLOW_SEALING. Only stdin survives the exec.
    let fd = unsafe { memfd_create(c"uke-ext4".as_ptr(), 3) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let file = unsafe { File::from_raw_fd(fd) };
    file.set_len(len)?;
    helper(
        &file,
        "/bin/mke2fs",
        &[
            "-q",
            "-F",
            "-t",
            "ext4",
            "-b",
            "4096",
            "-m",
            "0",
            "-E",
            "nodiscard,lazy_itable_init=0,lazy_journal_init=0",
        ],
    )?;
    // F_ADD_SEALS: WRITE | GROW | SHRINK | SEAL.
    check(
        unsafe { fcntl(fd, 1033, 15) } == 0 && file.metadata()?.len() == len,
        "Could not seal ext4 image",
    )?;
    let sb = read_at(&file, 1024, 1024)?;
    check(
        sb[56..58] == [0x53, 0xef]
            && word(&sb, 24) == 2
            && word(&sb, 4) as u64 == len / 4096
            && word(&sb, 336) == 0
            && word(&sb, 96) & 0x40 != 0,
        "Unexpected ext4 geometry",
    )?;
    helper(&file, "/bin/e2fsck", &["-fn"])?;
    Ok(file)
}

fn install(
    file: &File,
    plan: &Plan,
    progress: &AtomicU64,
    validate: impl Fn() -> Result<()>,
) -> Result<()> {
    let d = &plan.disk;
    let e = plan.entry();
    let base = wide(e, 32) * d.sector;
    let len = (wide(e, 40) - wide(e, 32) + 1) * d.sector;
    check(
        matches!(plan.edit,Edit::Ext4(n) if n==plan.index as u64)
            && d.usb
            && plan.before == plan.after
            && fits(len)
            && base + len <= d.bytes,
        "Invalid format plan",
    )?;
    let mut buf = vec![0; MIB as usize];
    let mut block = vec![0; MIB as usize];
    let offsets = || (0..len / MIB).map(|i| i * MIB);
    // Even one nonzero byte anywhere, including an old backup superblock,
    // refuses the whole operation before the first write.
    for pos in offsets() {
        file.read_exact_at(&mut buf, base + pos)?;
        check(
            buf.iter().all(|v| *v == 0),
            "Partition contains data. Nothing written",
        )?;
        progress.store(pos + MIB, Ordering::Relaxed);
    }
    let src = image(len)?;
    check(
        Gpt::read(file, d)? == plan.before,
        "GPT changed during preparation",
    )?;
    validate()?;
    let mut copy = || -> Result<()> {
        // Publish the primary superblock last. Blank chunks need no writes.
        for pos in offsets().rev() {
            src.read_exact_at(&mut block, pos)?;
            if block.iter().any(|v| *v != 0) {
                if pos == 0 {
                    file.sync_all()?;
                }
                file.write_all_at(&block, base + pos)?;
            }
            progress.store(2 * len - pos, Ordering::Relaxed);
        }
        file.sync_all()?;
        for pos in offsets() {
            src.read_exact_at(&mut block, pos)?;
            file.read_exact_at(&mut buf, base + pos)?;
            check(block == buf, "ext4 readback mismatch")?;
            progress.store(2 * len + pos + MIB, Ordering::Relaxed);
        }
        check(
            Gpt::read(file, d)? == plan.before,
            "GPT changed during formatting",
        )
    };
    copy().map_err(|e| {
        io::Error::other(format!(
            "Format interrupted. Do not use this partition. {e}"
        ))
    })
}

pub(super) struct Job {
    task: JoinHandle<Result<String>>,
    progress: Arc<AtomicU64>,
    total: u64,
}
impl Job {
    pub(super) fn start(file: File, plan: Plan) -> Result<Self> {
        let e = plan.entry();
        let total = 3 * (wide(e, 40) - wide(e, 32) + 1) * plan.disk.sector;
        let progress = Arc::new(AtomicU64::new(0));
        let done = progress.clone();
        let task = thread::Builder::new()
            .name("uke-ext4".into())
            .spawn(move || {
                let d = &plan.disk;
                install(&file, &plan, &done, || {
                    power()?;
                    check(
                        Disk::identify(&d.node)? == *d && d.removable()?,
                        "USB changed",
                    )?;
                    d.kernel_map(&plan.before)?;
                    plan.matches(d, &plan.edit, d.activity()?)
                })?;
                check(Disk::identify(&d.node)? == *d, "USB changed after write")?;
                d.kernel_map(&plan.before)?;
                Ok(format!(
                    "Verified ext4 and GPT · {} #{}",
                    d.node, plan.index
                ))
            })?;
        Ok(Self {
            task,
            progress,
            total,
        })
    }
    pub(super) fn poll(job: &mut Option<Self>) -> Result<String> {
        let j = job.as_ref().ok_or(io::ErrorKind::InvalidInput)?;
        if !j.task.is_finished() {
            return Ok(format!(
                "busy {} {}",
                j.progress.load(Ordering::Relaxed),
                j.total
            ));
        }
        job.take()
            .unwrap()
            .task
            .join()
            .map_err(|_| io::Error::other("Format worker stopped"))?
    }
}

#[test]
fn fresh_ext4_requires_zeroes_and_exact_untouched_creation() {
    use super::tests::{image_size, save};
    for sector in [512, 4096] {
        let (file, d, g) = image_size(sector, 40 * MIB);
        let create = Plan::make(d.clone(), g, Edit::Create(2, 32), [0; 4], None).unwrap();
        save(&file, &d, &create.after);
        let target = |n, activity, undo| {
            Plan::make(
                d.clone(),
                create.after.clone(),
                Edit::Ext4(n),
                activity,
                undo,
            )
        };
        assert!(target(1, [0; 4], None).is_err());
        assert!(target(2, [0; 4], Some(&create)).is_err());
        assert!(target(1, [1; 4], Some(&create)).is_err());
        let plan = target(1, [0; 4], Some(&create)).unwrap();
        assert!(plan.write(&file).is_err());
        let progress = AtomicU64::new(0);
        file.write_all_at(b"before", 2 * MIB - 6).unwrap();
        file.write_all_at(b"after", 34 * MIB).unwrap();
        file.write_all_at(b"x", 34 * MIB - 1).unwrap();
        let result = install(&file, &plan, &progress, || {
            panic!("did not reject dirty extent")
        });
        assert!(result.unwrap_err().to_string().contains("contains data"));
        assert_eq!(read_at(&file, 2 * MIB, 4096).unwrap(), [0; 4096]);
        file.write_all_at(&[0], 34 * MIB - 1).unwrap();
        install(&file, &plan, &progress, || Ok(())).unwrap();
        assert_eq!(progress.load(Ordering::Relaxed), 96 * MIB);
        assert_eq!(read_at(&file, 2 * MIB + 1080, 2).unwrap(), [0x53, 0xef]);
        assert_eq!(read_at(&file, 2 * MIB - 6, 6).unwrap(), b"before");
        assert_eq!(read_at(&file, 34 * MIB, 5).unwrap(), b"after");
        assert_eq!(Gpt::read(&file, &d).unwrap(), create.after);
    }
    assert!(!fits(31 * MIB) && !fits(257 * MIB) && fits(256 * MIB));
}

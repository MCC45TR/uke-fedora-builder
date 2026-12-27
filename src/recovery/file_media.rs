// SPDX-License-Identifier: MIT
//! Local panel bridge. No socket or command-line callers. Report only removable
//! Linux data extents. Never use a target path supplied by the graphical client.
use super::*;
use crate::{
    files::{self, exchange_tools::Digest},
    Backend,
};
use std::{
    ffi::{c_char, CStr},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    thread::JoinHandle,
};
#[derive(Default)]
pub(crate) struct State {
    selection: Option<Selection>,
    running: Option<Job>,
}
impl State {
    pub(crate) fn reset_selection(&mut self) {
        self.selection = None
    }
}
struct Job {
    handle: JoinHandle<Result<String>>,
    done: Arc<AtomicU64>,
    total: u64,
}
struct Target {
    disk: Disk,
    table: Gpt,
    activity: [u64; 4],
    part: Part,
}
struct Selection {
    targets: Vec<Target>,
    path: String,
    stamp: [u64; 5],
    reviewed: Option<(usize, Instant)>,
}
fn stamp(f: &File) -> Result<[u64; 5]> {
    let m = f.metadata()?;
    check(m.is_file(), "Not a regular file")?;
    Ok([
        m.dev(),
        m.ino(),
        m.len(),
        m.ctime() as u64,
        m.ctime_nsec() as u64,
    ])
}
fn eligible(d: &Disk, g: &Gpt, p: &Part, size: u64) -> bool {
    let at = (p.index - 1) * 128;
    d.usb
        && g.entries[at..at + 16] == LINUX_DATA
        && wide(&g.entries, at + 48) == 0
        && size >= d.sector
        && size % d.sector == 0
        && size <= (p.last - p.first + 1) * d.sector
}
fn source(f: &File) -> Result<[u64; 5]> {
    let s = stamp(f)?;
    let mut h = [0u8; 512];
    f.read_exact_at(&mut h, 0)?;
    check(
        !h.starts_with(&[0x3a, 0xff, 0x26, 0xed])
            && !h.starts_with(b"PK\x03\x04")
            && !h.starts_with(b"ANDROID!")
            && !h.starts_with(b"VNDRBOOT")
            && !(h[510..] == [0x55, 0xaa]
                && h[446..510]
                    .chunks_exact(16)
                    .any(|e| e[4] != 0 && word(e, 12) > 0)),
        "Select a raw partition image, not a boot, sparse, ZIP or whole disk image",
    )?;
    Ok(s)
}
fn discover(size: u64) -> Result<Vec<Target>> {
    let mut result = Vec::new();
    for entry in fs::read_dir("/sys/block")? {
        let node = format!("/dev/{}", entry?.file_name().to_string_lossy());
        let Ok(disk) = Disk::identify(&node) else {
            continue;
        };
        if !disk.usb {
            continue;
        }
        let Ok(file) = disk.open(true, false) else {
            continue;
        };
        let Ok(table) = Gpt::read(&file, &disk) else {
            continue;
        };
        if disk.kernel_map(&table).is_err() {
            continue;
        }
        let activity = disk.activity()?;
        for part in table.parts(&disk)? {
            if eligible(&disk, &table, &part, size) && result.len() < 128 {
                result.push(Target {
                    disk: disk.clone(),
                    table: table.clone(),
                    activity,
                    part,
                });
            }
        }
    }
    check(
        !result.is_empty(),
        "No idle removable USB Linux data partition fits this image",
    )?;
    Ok(result)
}
impl Target {
    fn label(&self) -> String {
        format!(
            "{}{}   {} MiB   {}",
            self.disk.node,
            self.part.index,
            (self.part.last - self.part.first + 1) * self.disk.sector / MIB,
            self.part.name
        )
    }
    fn open(&self, write: bool) -> Result<File> {
        let d = &self.disk;
        check(
            d.usb && Disk::identify(&d.node)? == *d,
            "USB device replaced",
        )?;
        let f = d.open(true, write)?;
        d.kernel_map(&self.table)?;
        check(
            d.activity()? == self.activity && Gpt::read(&f, d)? == self.table,
            "USB layout or activity changed",
        )?;
        Ok(f)
    }
}
fn write_extent(
    src: &File,
    dst: &File,
    target: &Target,
    expected: [u64; 5],
    progress: &AtomicU64,
) -> Result<String> {
    let d = &target.disk;
    let len = expected[2];
    check(
        source(src)? == expected && eligible(d, &target.table, &target.part, len),
        "Source or destination changed",
    )?;
    let base = target.part.first * d.sector;
    let mut buf = vec![0u8; 1024 * 1024];
    let mut hash = Digest::new()?;
    let mut pos = 0;
    while pos < len {
        let block = &mut buf[..(len - pos).min(MIB) as usize];
        src.read_exact_at(block, pos)?;
        hash.update(block)?;
        dst.write_all_at(block, base + pos)?;
        pos += block.len() as u64;
        progress.store(pos, Ordering::Relaxed);
    }
    dst.sync_all()?;
    check(stamp(src)? == expected, "Source changed while writing")?;
    let digest = hash.finish()?;
    let mut verify = Digest::new()?;
    pos = 0;
    while pos < len {
        let block = &mut buf[..(len - pos).min(MIB) as usize];
        dst.read_exact_at(block, base + pos)?;
        verify.update(block)?;
        pos += block.len() as u64;
        progress.store(pos + len, Ordering::Relaxed);
    }
    check(
        verify.finish()? == digest && Gpt::read(dst, d)? == target.table,
        "Readback mismatch",
    )?;
    Ok(digest)
}
fn poll(state: &mut State) -> Result<String> {
    let job = state.running.as_ref().ok_or(io::ErrorKind::InvalidInput)?;
    if !job.handle.is_finished() {
        return Ok(format!(
            "busy {} {}",
            job.done.load(Ordering::Relaxed),
            job.total
        ));
    }
    let handle = state
        .running
        .take()
        .ok_or(io::ErrorKind::InvalidInput)?
        .handle;
    let reply = handle
        .join()
        .map_err(|_| io::Error::other("Task stopped"))??;
    Ok(format!("done {reply}"))
}
fn dispatch(b: &mut Backend, op: i32, path: &str, index: usize) -> Result<String> {
    let invalid = || io::Error::from(io::ErrorKind::InvalidInput);
    if op == 4 {
        return poll(&mut b.file_media);
    }
    check(
        std::process::id() == 1
            && b.touched
            && b.file_rw
            && !b.network_active
            && !b.layout_frozen
            && !b.sharing
            && b.serial.is_none()
            && b.session.is_none()
            && b.fs_job.is_none()
            && !b.provision_media
            && !b.repair_active
            && !b.guest_active
            && b.authenticated()
            && b.file_media.running.is_none()
            && crate::repair::local_allowed(),
        "Use a local authenticated offline session",
    )?;
    if op == 6 {
        // Closing the file worker also closes its mount handles.
        check(
            b.file_usb && files::mode(b, false) == 0 && files::mode(b, true) == 0,
            "USB unmount failed",
        )?;
        return Ok("ok".into());
    }
    if op == 8 && path.starts_with("home/") && path.to_ascii_lowercase().ends_with(".img") {
        check(!b.file_usb, "Unmount external storage first")?;
        let input = files::image_source(b, path)?;
        mount_image(&input)?;
        b.file_usb = true;
        return Ok("mounted".into());
    }
    if op == 5 && path.to_ascii_lowercase().ends_with(".zip") {
        let file = files::image_source(b, path)?;
        let total = file.metadata()?.len();
        let handle = std::thread::Builder::new()
            .name("uke-zip".into())
            .spawn(move || {
                crate::usb::stage_local(file)?;
                Ok("zip".into())
            })?;
        b.file_media.running = Some(Job {
            handle,
            done: Arc::default(),
            total,
        });
        return Ok("started".into());
    }
    if op == 7 {
        check(files::mode(b, false) == 0, "Cannot close write session")?;
        return Ok("ok".into());
    }
    check(
        !b.file_usb && path.starts_with("home/") && path.to_ascii_lowercase().ends_with(".img"),
        "Unmount USB first and select a local IMG file",
    )?;
    let file = files::image_source(b, path)?;
    let stamp = source(&file)?;
    if op == 1 {
        b.file_media.selection = None;
        let targets = discover(stamp[2])?;
        let text = targets
            .iter()
            .map(Target::label)
            .collect::<Vec<_>>()
            .join("\n");
        b.file_media.selection = Some(Selection {
            path: path.into(),
            stamp,
            targets,
            reviewed: None,
        });
        return Ok(text);
    }
    let mut sel = b.file_media.selection.take().ok_or_else(invalid)?;
    check(
        sel.path == path && sel.stamp == stamp && index < sel.targets.len(),
        "Select the image again",
    )?;
    let target = &sel.targets[index];
    power()?;
    if op == 2 {
        target.open(false)?;
        let text = format!(
            "{} · LBA {}–{}",
            target.label(),
            target.part.first,
            target.part.last
        );
        sel.reviewed = Some((index, Instant::now()));
        b.file_media.selection = Some(sel);
        return Ok(text);
    }
    check(
        op == 3
            && sel
                .reviewed
                .is_some_and(|(n, t)| n == index && (2..45).contains(&t.elapsed().as_secs())),
        "Confirmation expired",
    )?;
    let target = sel.targets.swap_remove(index);
    let dst = target.open(true)?;
    let done = Arc::new(AtomicU64::new(0));
    let progress = done.clone();
    let handle = std::thread::Builder::new()
        .name("uke-image".into())
        .spawn(move || write_extent(&file, &dst, &target, stamp, &progress))?;
    b.file_media.running = Some(Job {
        handle,
        done,
        total: stamp[2] * 2,
    });
    Ok("started".into())
}
#[no_mangle]
extern "C" fn local_media(
    b: &mut Backend,
    op: i32,
    src: *const c_char,
    index: usize,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    if out.is_null() || cap < 32768 || src.is_null() {
        return 22;
    }
    let Ok(s) = unsafe { CStr::from_ptr(src) }.to_str() else {
        return 22;
    };
    let (rc, text) = match dispatch(b, op, s, index) {
        Ok(t) => (0, t),
        Err(e) => (1, e.to_string()),
    };
    if text.len() >= cap {
        return 75;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(text.as_ptr(), out.cast(), text.len());
        *out.add(text.len()) = 0;
    }
    rc
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn partition_image_cannot_escape_reviewed_extent() {
        for sector in [512, 4096] {
            let (dest, disk, mut table) = super::super::tests::image(sector);
            table.create(&disk, 2, 3).unwrap();
            super::super::tests::save(&dest, &disk, &table);
            let part = table.parts(&disk).unwrap().remove(0);
            let mut target = Target {
                disk,
                table,
                part,
                activity: [0; 4],
            };
            let (src, _, _) = super::super::tests::image(sector);
            src.set_len(MIB + sector).unwrap();
            assert!(source(&src).is_err());
            src.write_all_at(&[0x38; 512], 0).unwrap();
            src.write_all_at(&[0x45], MIB + sector - 1).unwrap();
            let stamp = source(&src).unwrap();
            let counter = AtomicU64::new(0);
            dest.write_all_at(b"AB", 2 * MIB - 2).unwrap();
            dest.write_all_at(b"CD", 2 * MIB + stamp[2]).unwrap();
            target.disk.usb = false;
            assert!(write_extent(&src, &dest, &target, stamp, &counter).is_err());
            target.disk.usb = true;
            assert!(!eligible(
                &target.disk,
                &target.table,
                &target.part,
                3 * MIB + sector
            ));
            assert!(!eligible(&target.disk, &target.table, &target.part, 1111));
            let hash = write_extent(&src, &dest, &target, stamp, &counter).unwrap();
            assert_eq!(hash.len(), 64);
            assert_eq!(counter.load(Ordering::Relaxed), stamp[2] * 2);
            assert_eq!(read_at(&dest, 2 * MIB - 2, 3).unwrap(), b"AB8");
            assert_eq!(read_at(&dest, 2 * MIB + stamp[2] - 1, 3).unwrap(), b"ECD");
            src.set_len(2 * MIB).unwrap();
            assert!(write_extent(&src, &dest, &target, stamp, &counter).is_err());
        }
    }
}

// UAPI linux/loop.h. The kernel releases the mapping on the last close after
// unmount. No partition scanning, writable descriptors or journal replay.
#[repr(C)]
struct LoopConfig {
    fd: u32,
    block_size: u32,
    identity: [u64; 5],
    metadata: [u32; 3],
    flags: u32,
    names_keys: [u8; 160],
    init: [u64; 2],
    reserved: [u64; 8],
}
fn image_kind(input: &File) -> Result<(&'static str, &'static str)> {
    let mut bytes = [0; 2048];
    input.read_exact_at(&mut bytes, 0)?;
    if &bytes[..4] == b"hsqs" {
        Ok(("squashfs", ""))
    } else if bytes[1080..1082] == [0x53, 0xef] {
        Ok(("ext4", "noload"))
    } else {
        Err(io::Error::other("Use an ext4 or SquashFS filesystem image"))
    }
}
fn mount_image(input: &File) -> Result<()> {
    let (fs, opts) = image_kind(input)?;
    let ctl = File::open("/dev/loop-control")?;
    let n = unsafe { ioctl(ctl.as_raw_fd(), 0x4c82) };
    check((0..4096).contains(&n), "No free loop device")?;
    let path = format!("/dev/loop{n}");
    let dev = File::open(&path)?;
    let cfg = LoopConfig {
        fd: input.as_raw_fd() as u32,
        block_size: 0,
        identity: [0; 5],
        metadata: [0; 3],
        flags: 1 | 4,
        names_keys: [0; 160],
        init: [0; 2],
        reserved: [0; 8],
    };
    if unsafe { ioctl(dev.as_raw_fd(), 0x4c0a, &cfg) } != 0 {
        return Err(io::Error::last_os_error());
    }
    check(
        crate::mount_fs(&path, "/usb", fs, 15, opts),
        "Read-only mount failed",
    )
}
#[test]
fn loop_configuration_and_image_type() {
    assert_eq!(std::mem::size_of::<LoopConfig>(), 304);
    assert_eq!(std::mem::offset_of!(LoopConfig, flags), 60);
    let (f, _, _) = super::tests::image(512);
    assert!(image_kind(&f).is_err());
    f.write_all_at(&[0x53, 0xef], 1080).unwrap();
    assert_eq!(image_kind(&f).unwrap(), ("ext4", "noload"));
    f.write_all_at(b"hsqs", 0).unwrap();
    assert_eq!(image_kind(&f).unwrap().0, "squashfs");
}

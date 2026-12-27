// SPDX-License-Identifier: MIT
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
    process::Command,
};
const ROOT: &str = "/var/lib/uke-recovery";
fn require(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::Error::other(
            "Recovery state or payload verification failed",
        ))
    }
}
pub(super) fn atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let dir = path.parent().unwrap();
    let tmp = dir.join(format!(".new-{}", std::process::id()));
    let mut f = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let result = (|| {
        f.write_all(bytes)?;
        f.sync_all()?;
        fs::rename(&tmp, path)?;
        File::open(dir)?.sync_all()
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}
// A freshly installed Fedora image can omit the bootloader suffix. Do not
// infer a running slot from the next UFS selection, or override a bad hint.
fn fedora_slot(
    cmd: &str,
    config: &str,
    prove: impl FnOnce() -> io::Result<i32>,
) -> io::Result<i32> {
    let slot = super::observed(cmd, config);
    if slot != 0 {
        return Ok(slot);
    }
    require(
        !cmd.split_whitespace()
            .any(|t| t.split('=').next() == Some("androidboot.slot_suffix"))
            && !config.lines().any(|line| {
                line.split('=').next().unwrap_or("").trim() == "androidboot.slot_suffix"
            }),
    )?;
    let slot = prove()?;
    require(matches!(slot, 1 | 2))?;
    Ok(slot)
}
const SLOT_QUERY: &str = r#"
    select(.running_kernel == $release)
    | select(.current_slot_source == "bootloader_and_kernel_hash" or
             .current_slot_source == "unique_running_kernel_hash")
    | .current_slot as $slot
    | select((.slots | map(.slot) | sort) == ["a","b"])
    | select(any(.slots[]; .slot == $slot and .matches_running_kernel == true and .kernel_release == $release))
    | select(any(.slots[]; .slot != $slot and .matches_running_kernel == false))
    | $slot"#;

#[test]
fn recovery_bootloader_and_unique_hash_evidence() {
    use std::process::Stdio;
    let check = |source: &str, other: bool, slot: &str| {
        let mut jq = Command::new("/usr/bin/jq")
            .args(["-er", "--arg", "release", "test", SLOT_QUERY])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        write!(jq.stdin.take().unwrap(), r#"{{
            "running_kernel":"test","current_slot":"{slot}","current_slot_source":"{source}",
            "slots":[{{"slot":"a","matches_running_kernel":true,"kernel_release":"test"}},
                     {{"slot":"b","matches_running_kernel":{other},"kernel_release":"previous"}}]}}"#).unwrap();
        let result = jq.wait_with_output().unwrap();
        result.status.success() && result.stdout == b"a\n"
    };
    for source in ["bootloader_and_kernel_hash", "unique_running_kernel_hash"] {
        assert!(check(source, false, "a"));
        assert!(!check(source, true, "a"));
        assert!(!check(source, false, "b"));
    }
    assert!(!check("unknown", false, "a"));
}

fn running_image_slot() -> io::Result<i32> {
    use std::process::Stdio;
    let mut ctl = Command::new("/usr/bin/ukectl")
        .env_clear()
        .env("PATH", "/usr/bin:/usr/sbin")
        .args(["update", "status", "--json"])
        .stdout(Stdio::piped())
        .spawn()?;
    let parsed = Command::new("/usr/bin/jq")
        .env_clear()
        .args([
            "-er",
            "--arg",
            "release",
            &super::read("/proc/sys/kernel/osrelease"),
            SLOT_QUERY,
        ])
        .stdin(ctl.stdout.take().unwrap())
        .output();
    require(ctl.wait()?.success())?;
    let parsed = parsed?;
    require(parsed.status.success())?;
    Ok(match parsed.stdout.as_slice() {
        b"a\n" => 1,
        b"b\n" => 2,
        _ => 0,
    })
}
pub(super) fn verified_boot() -> io::Result<String> {
    let boot = super::read("/proc/sys/kernel/random/boot_id");

    let compat = super::read("/proc/device-tree/compatible");
    require(
        boot.len() == 36
            && matches!(
                super::read("/proc/device-tree/model").as_str(),
                "POCO Pad X1" | "Xiaomi Pad 7"
            )
            && ["xiaomi,uke", "qcom,sm7675"]
                .iter()
                .all(|name| compat.split('\0').any(|s| s == *name)),
    )?;
    Ok(boot)
}

pub fn command(op: &str) -> io::Result<()> {
    let dir = Path::new(ROOT);
    let meta = dir.symlink_metadata()?;
    require(
        meta.is_dir() && meta.uid() == 0 && meta.mode() & 0o077 == 0 && dir.canonicalize()? == dir,
    )?;
    let lock = File::open(dir)?;
    if !super::runtime_ab::acquire(lock.try_lock(), op == "--recovery-sync", "recovery_busy")? {
        return Ok(());
    }
    let boot = verified_boot()?;
    let slot = || fedora_slot(
        &super::read("/proc/cmdline"),
        &super::read("/proc/bootconfig"),
        running_image_slot,
    );
    if matches!(op, "--recovery-plan" | "--recovery-update" | "--recovery-sync") {
        if dir.join("firmware-request").try_exists()? {
            println!("recovery_pair=firmware_pending");
            return require(op == "--recovery-sync");
        }
        return super::runtime_ab::update(op, slot);
    }
    let slot = slot()?;
    match op {
        "--firmware-update" => super::firmware::stage(dir, &boot),
        "--firmware-apply" => super::firmware::apply(dir, &boot),
        "--firmware-audit" => super::firmware::audit(),
        "--status" | "--check" => {
            let pair = matched(slot);
            println!(
                "mode=standalone\nversion={}\nsystem_slot={slot}\nboot_pair={}",
                super::VERSION,
                if pair.is_ok() {
                    "matched"
                } else {
                    "unverified"
                }
            );
            if let Err(reason) = pair {
                println!("boot_pair_reason={reason}");
            }
            Ok(())
        }
        "--reboot-recovery" => {
            super::firmware::guards()?;
            require(!dir.join("firmware-request").try_exists()?)?;
            matched(slot).map_err(|reason| {
                io::Error::other(format!(
                    "No verified standalone kernel and recovery pair ({reason}). Reboot cancelled."
                ))
            })?;
            require(super::run(
                "/usr/bin/systemctl",
                &["reboot", "--reboot-argument=recovery"],
            ))
        }
        _ => Err(io::ErrorKind::InvalidInput.into()),
    }
}
#[test]
fn valid_slot_or_unique_image_required() {
    assert!(fedora_slot("androidboot.slot_suffix=_x", "", || Ok(1)).is_err());
    assert!(fedora_slot("", "", || Ok(0)).is_err());
    assert_eq!(fedora_slot("", "", || Ok(2)).unwrap(), 2);
    assert_eq!(
        fedora_slot("androidboot.slot_suffix=_a", "", || panic!()).unwrap(),
        1
    );
}

// A normal Android v4 carrier has no kernel. Only request a hardware
// Recovery boot for the approved Image that pins these exact zstd bytes.
// The in-kernel selector repeats the check before unpacking anything.
const SELECTOR: &[u8] = b"Uke: verified recovery ramdisk, skipping embedded root";
pub(super) fn recovery_archive(mut input: impl io::Read) -> io::Result<Vec<u8>> {
    let mut h = [0u8; 4096];
    input.read_exact(&mut h)?;
    let word = |i: usize| u32::from_le_bytes(h[i..i + 4].try_into().unwrap()) as usize;
    let len = word(12);
    require(
        h.starts_with(b"ANDROID!")
            && word(8) == 0
            && word(20) == 1584
            && word(40) == 4
            && (4..=100 * 1024 * 1024 - 4096).contains(&len)
            && h[24..40].iter().chain(&h[44..]).all(|x| *x == 0),
    )?;
    let mut data = vec![0u8; len];
    input.read_exact(&mut data)?;
    require(data.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]))?;
    Ok(data)
}
pub(crate) fn recovery_digest(input: impl io::Read) -> io::Result<(u32, [u8; 32])> {
    let data = recovery_archive(input)?;
    archive_digest(&data)
}
pub(super) fn archive_digest(data: &[u8]) -> io::Result<(u32, [u8; 32])> {
    let len = data.len();
    #[link(name = "crypto")]
    unsafe extern "C" {
        fn SHA256(p: *const u8, len: usize, out: *mut u8) -> *mut u8;
    }
    let mut digest = [0; 32];
    require(!unsafe { SHA256(data.as_ptr(), data.len(), digest.as_mut_ptr()) }.is_null())?;
    Ok((len as u32, digest))
}
// Read the one retained record emitted by the production kernel. The
// marker or a digest occurring elsewhere in the file is insufficient.
const MAGIC: &[u8; 16] = b"UKE-RECOVERY-V1\0";
pub(crate) fn kernel_record(mut image: impl io::Read) -> io::Result<(u32, [u8; 32])> {
    const WIDTH: usize = 16 + 4 + 32;
    let mut block = vec![0; 128 * 1024];
    let mut keep = 0;
    let mut selector = false;
    let mut record = None;
    loop {
        let count = image.read(&mut block[keep..])?;
        if count == 0 {
            break;
        }
        let end = keep + count;
        selector |= block[..end].windows(SELECTOR.len()).any(|s| s == SELECTOR);
        for r in block[..end]
            .windows(WIDTH)
            .skip(keep.saturating_sub(WIDTH - 1))
        {
            if r.starts_with(MAGIC) {
                require(record.is_none())?;
                let len = u32::from_le_bytes(r[16..20].try_into().unwrap());
                require((4..=100 * 1024 * 1024 - 4096).contains(&len))?;
                record = Some((len, r[20..].try_into().unwrap()));
            }
        }
        keep = end.min(SELECTOR.len().max(WIDTH) - 1);
        block.copy_within(end - keep..end, 0);
    }
    require(selector)?;
    record.ok_or_else(|| io::Error::other("Missing standalone Recovery record"))
}

// A kernel built with UKE-RECOVERY-ANY-V1 accepts an independently
// installed Recovery, as OrangeFox does. Its modules still belong to one
// kernel, so the slot's carrier must have been composed for this release.
const ANY: &[u8] = b"UKE-RECOVERY-ANY-V1\0";
const INDEPENDENT: &[u8] = b"Uke: independent recovery ramdisk, skipping embedded root";
fn independent_kernel(image: &[u8]) -> bool {
    let has = |needle: &[u8]| image.windows(needle.len()).any(|w| w == needle);
    has(ANY) && has(INDEPENDENT)
}
fn composed_for(archive: &[u8], release: &str) -> bool {
    let name = format!("lib/modules/{release}/modules.dep\0");
    super::compose::unzstd(archive)
        .is_ok_and(|cpio| cpio.windows(name.len()).any(|w| w == name.as_bytes()))
}

fn matched(slot: i32) -> Result<(), &'static str> {
    use std::os::unix::fs::FileTypeExt;
    let suffix = match slot {
        1 => "a",
        2 => "b",
        _ => return Err("unknown_slot"),
    };
    if running_image_slot().ok() != Some(slot) {
        return Err("slot_evidence_mismatch");
    }
    let release = super::read("/proc/sys/kernel/osrelease");
    let kernel = File::open(format!("/usr/lib/modules/{release}/vmlinuz"))
        .map_err(|_| "kernel_unavailable")?;
    let meta = kernel.metadata().map_err(|_| "kernel_unavailable")?;
    if !meta.is_file() || meta.len() > 96 * 1024 * 1024 - 4096 {
        return Err("invalid_kernel_file");
    }
    let mut image = Vec::new();
    io::Read::read_to_end(&mut io::Read::take(&kernel, 96 * 1024 * 1024), &mut image)
        .map_err(|_| "kernel_unavailable")?;
    let independent = independent_kernel(&image);
    let pin = if independent {
        None
    } else {
        Some(kernel_record(image.as_slice()).map_err(|_| "kernel_selector_missing_or_invalid")?)
    };
    let recovery = File::open(format!("/dev/disk/by-partlabel/recovery_{suffix}"))
        .map_err(|_| "recovery_unavailable")?;
    if !recovery
        .metadata()
        .map_err(|_| "recovery_unavailable")?
        .file_type()
        .is_block_device()
    {
        return Err("invalid_recovery_device");
    }
    let Some(pin) = pin else {
        let archive = recovery_archive(recovery).map_err(|_| "invalid_recovery_ramdisk")?;
        return if composed_for(&archive, &release) {
            Ok(())
        } else {
            Err("recovery_not_composed_for_kernel")
        };
    };
    let actual = recovery_digest(recovery).map_err(|_| "invalid_recovery_ramdisk")?;
    if pin != actual {
        return Err("recovery_ramdisk_mismatch");
    }
    Ok(())
}
#[test]
fn independent_kernel_needs_marker_and_selector() {
    let mut image = b"xxUKE-RECOVERY-ANY-V1\0yy".to_vec();
    assert!(!independent_kernel(&image));
    image.extend_from_slice(INDEPENDENT);
    assert!(independent_kernel(&image));
    assert!(!independent_kernel(INDEPENDENT));
}
#[test]
fn standalone_pair_rejects_stale_or_truncated_carrier() {
    let mut bytes = vec![0; 4096];
    bytes[..8].copy_from_slice(b"ANDROID!");
    for (offset, n) in [(12, 5u32), (20, 1584), (40, 4)] {
        bytes[offset..offset + 4].copy_from_slice(&n.to_le_bytes());
    }
    bytes.extend([0x28, 0xb5, 0x2f, 0xfd, 0]);
    let digest = recovery_digest(&bytes[..]).unwrap();
    let mut kernel = vec![0; 128 * 1024 - 16];
    kernel.extend(MAGIC);
    kernel.extend(digest.0.to_le_bytes());
    kernel.extend(digest.1);
    assert!(kernel_record(&kernel[..]).is_err());
    kernel.extend(SELECTOR);
    assert_eq!(kernel_record(&kernel[..]).unwrap(), digest);
    let mut duplicate = kernel.clone();
    duplicate.extend(&kernel);
    assert!(kernel_record(&duplicate[..]).is_err());
    let mut legacy = SELECTOR.to_vec();
    legacy.extend(digest.1);
    assert!(kernel_record(&legacy[..]).is_err());
    bytes[4100] = 1;
    assert_ne!(
        kernel_record(&kernel[..]).unwrap(),
        recovery_digest(&bytes[..]).unwrap()
    );
    assert!(recovery_digest(&bytes[..4100]).is_err());
    bytes[8] = 1;
    assert!(recovery_digest(&bytes[..]).is_err());
}

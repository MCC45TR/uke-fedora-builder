// SPDX-License-Identifier: MIT

use std::io;

const FIRST_UTC: i64 = 1_577_836_800;
const LAST_UTC: i64 = 4_102_444_800;
const MAGIC: [u8; 8] = *b"UKERTC\x01\0";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct Record {
    counter: u32,
    utc: i64,
}

impl Record {
    fn new(counter: u32, utc: i64) -> io::Result<Self> {
        utc_bounds(utc)?;
        Ok(Self { counter, utc })
    }

    fn mapped(self, counter: u32) -> io::Result<i64> {
        let elapsed = counter.checked_sub(self.counter).ok_or_else(|| {
            invalid("RTC counter reset or wrapped; trusted reprovisioning required")
        })?;
        let utc = self.utc + i64::from(elapsed);
        if utc >= LAST_UTC {
            return Err(invalid("Counter clock UTC exceeds supported range"));
        }
        Ok(utc)
    }

    #[cfg(test)]
    pub(super) fn encode(self) -> [u8; 32] {
        let mut data = [0; 32];
        data[..8].copy_from_slice(&MAGIC);
        data[8..16].copy_from_slice(&u64::from(self.counter).to_le_bytes());
        data[16..24].copy_from_slice(&self.utc.to_le_bytes());
        let checksum = crc32(&data[..24]);
        data[24..28].copy_from_slice(&checksum.to_le_bytes());
        data
    }

    pub(super) fn decode(data: &[u8; 32]) -> io::Result<Self> {
        let expected = u32::from_le_bytes(data[24..28].try_into().unwrap());
        if data[..8] != MAGIC || data[28..] != [0; 4] || crc32(&data[..24]) != expected {
            return Err(invalid(
                "Invalid private counter clock record format/checksum",
            ));
        }
        let counter = u32::try_from(u64::from_le_bytes(data[8..16].try_into().unwrap()))
            .map_err(|_| invalid("Invalid private counter clock anchor bounds"))?;
        let utc = i64::from_le_bytes(data[16..24].try_into().unwrap());
        Self::new(counter, utc).map_err(|_| invalid("Invalid private counter clock anchor bounds"))
    }
}

fn crc32(bytes: &[u8]) -> u32 {
    let mut checksum = u32::MAX;
    for &byte in bytes {
        checksum ^= u32::from(byte);
        for _ in 0..8 {
            let mask = (checksum & 1).wrapping_neg();
            checksum = (checksum >> 1) ^ (0xedb8_8320 & mask);
        }
    }
    !checksum
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn utc_bounds(value: i64) -> io::Result<()> {
    if !(FIRST_UTC..LAST_UTC).contains(&value) {
        return Err(invalid("Counter clock UTC outside supported bounds"));
    }
    Ok(())
}

// Read-only counterpart of uke-install-profile clock-restore. The installed
// root is mounted read-only. Never run a program from it or set the PMIC.
use std::{
    fs,
    os::unix::fs::MetadataExt,
    path::Path,
    time::{Duration, Instant},
};
fn anchor(root: &Path) -> Option<Record> {
    let mut p = root.to_owned();
    for dir in ["", "var", "lib", "senemos", "installation"] {
        if !dir.is_empty() {
            p.push(dir);
        }
        let m = p.symlink_metadata().ok()?;
        if !m.is_dir()
            || m.uid() != 0
            || m.mode() & 0o022 != 0
            || (dir == "installation" && m.mode() & 0o7777 != 0o700)
        {
            return None;
        }
    }
    p.push("rtc-counter-offset");
    let m = p.symlink_metadata().ok()?;
    if !m.is_file() || m.uid() != 0 || m.nlink() != 1 || m.len() != 32 || m.mode() & 0o7777 != 0o600
    {
        return None;
    }
    Record::decode(&fs::read(p).ok()?.try_into().ok()?).ok()
}
fn sample() -> Option<u32> {
    let rtc = Path::new("/sys/class/rtc/rtc0");
    if rtc.join("device/of_node").canonicalize().ok()?
        != Path::new("/sys/firmware/devicetree/base/soc/qcom,spmi@c42d000/qcom,pmk8550@0/rtc@6100")
        || rtc.join("device/driver").canonicalize().ok()?
            != Path::new("/sys/bus/platform/drivers/rtc-pm8xxx")
    {
        return None;
    }
    crate::read(rtc.join("since_epoch")).parse().ok()
}
pub(super) fn restore(root: &Path) -> Option<()> {
    let record = anchor(root)?;
    let start = Instant::now();
    let first = sample()?;
    record.mapped(first).ok()?;
    for _ in 0..6 {
        std::thread::sleep(Duration::from_millis(250));
        let now = sample()?;
        if now == first {
            continue;
        }
        if now.checked_sub(first)? != 1
            || start.elapsed() > Duration::from_secs(3)
            || crate::date_ready()
        {
            return None;
        }
        let target = record.mapped(now).ok()?;
        if target < 20000 * 86400 {
            return None;
        }
        // Both target ABIs (aarch64 and x86_64 Linux) use two signed longs.
        unsafe extern "C" {
            fn clock_settime(id: i32, time: *const i64) -> i32;
        }
        if unsafe { clock_settime(0, [target, 0].as_ptr()) } != 0 {
            return None;
        }
        let utc = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .ok()?
            .as_secs();
        return (utc.abs_diff(record.mapped(sample()?).ok()? as u64) <= 2).then_some(());
    }
    None
}
#[test]
fn counter_anchor_integrity_and_bounds() {
    let r = Record::new(800, 1800000000).unwrap();
    let data = r.encode();
    assert_eq!(
        Record::decode(&data).unwrap().mapped(803).unwrap(),
        1800000003
    );
    assert!(r.mapped(799).is_err());
    assert!(r.mapped(u32::MAX).is_err());
    for i in 0..32 {
        let mut d = data;
        d[i] ^= 1;
        assert!(Record::decode(&d).is_err());
    }
}

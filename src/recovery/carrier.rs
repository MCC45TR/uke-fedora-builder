// SPDX-License-Identifier: MIT
// Host-only unsigned Android v4 recovery ramdisk carrier, following the
// field layout in ../boot/boot-image.cpp. It never opens a device for writing.
use std::{
    env,
    fs::{self, OpenOptions},
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::Path,
};
const PAGE: usize = 4096;
const LIMIT: usize = 100 * 1024 * 1024;
fn validate(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::ErrorKind::InvalidData.into())
    }
}
fn field(h: &[u8], at: usize) -> usize {
    u32::from_le_bytes(h[at..at + 4].try_into().unwrap()) as usize
}
fn encode(mut h: Vec<u8>, ramdisk: &[u8]) -> io::Result<Vec<u8>> {
    validate(
        h.len() == PAGE
            && h.starts_with(b"ANDROID!")
            && field(&h, 8) == 0
            && field(&h, 12) > 0
            && field(&h, 12) <= LIMIT - PAGE
            && field(&h, 20) == 1584
            && field(&h, 40) == 4
            && h[24..40].iter().chain(h[44..].iter()).all(|b| *b == 0),
    )?;
    validate(ramdisk.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]) && ramdisk.len() <= LIMIT - PAGE)?;
    h[12..16].copy_from_slice(&(ramdisk.len() as u32).to_le_bytes());
    // Do not claim the previous payload's Android security patch level.
    h[16..20].fill(0);
    h.extend_from_slice(ramdisk);
    h.resize(h.len().next_multiple_of(PAGE), 0);
    Ok(h)
}
fn main() -> io::Result<()> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let [header, cpio, output] = args.as_slice() else {
        return Err(io::Error::other(
            "Expected verified 4096-byte recovery header, CPIO.zst and NEW output",
        ));
    };
    for (p, limit) in [(header, PAGE), (cpio, LIMIT - PAGE)] {
        let m = fs::symlink_metadata(p)?;
        validate(m.is_file() && m.len() <= limit as u64)?;
    }
    let bytes = encode(fs::read(header)?, &fs::read(cpio)?)?;
    let mut f = OpenOptions::new()
        .write(true)
        .mode(0o600)
        .create_new(true)
        .open(Path::new(output))?;
    f.write_all(&bytes)?;
    f.sync_all()?;
    validate(fs::read(output)? == bytes)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn v4() {
        let mut h = vec![0; PAGE];
        h[..8].copy_from_slice(b"ANDROID!");
        h[12] = 1;
        h[20..24].copy_from_slice(&1584u32.to_le_bytes());
        h[40] = 4;
        let payload = [0x28, 0xb5, 0x2f, 0xfd];
        let v = encode(h.clone(), &payload).unwrap();
        assert_eq!(v.len(), 8192);
        assert_eq!(field(&v, 8), 0);
        assert_eq!(field(&v, 12), 4);
        assert_eq!(&v[PAGE..PAGE + 4], &payload);
        for i in [0, 8, 20, 24, 40, 44, 1580] {
            let mut bad = h.clone();
            bad[i] ^= 1;
            assert!(encode(bad, &payload).is_err())
        }
    }
}

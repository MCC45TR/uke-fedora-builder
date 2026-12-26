// SPDX-License-Identifier: MIT
//! Bounded binary operations in the same private RAM tree. Binary data
//! never uses the line protocol. New destinations are always exclusive.
use super::*;
use std::{ffi::c_void, os::unix::fs::OpenOptionsExt};

fn digest(cmd: &str, data: &[u8]) -> Result<String> {
    unsafe extern "C" {
        fn EVP_sha256() -> *mut c_void;
        fn EVP_sha512() -> *mut c_void;
        fn EVP_blake2b512() -> *mut c_void;
        fn EVP_Digest(
            data: *const u8,
            len: usize,
            out: *mut u8,
            n: *mut u32,
            md: *mut c_void,
            engine: *mut c_void,
        ) -> i32;
    }
    let mut bytes = [0u8; 64];
    let mut len = 0;
    unsafe {
        let method = match cmd {
            "sha256sum" => EVP_sha256(),
            "sha512sum" => EVP_sha512(),
            "b2sum" => EVP_blake2b512(),
            _ => return Err(bad()),
        };
        check(
            !method.is_null()
                && EVP_Digest(
                    data.as_ptr(),
                    data.len(),
                    bytes.as_mut_ptr(),
                    &mut len,
                    method,
                    std::ptr::null_mut(),
                ) == 1,
        )?;
    }
    check(len == if cmd == "sha256sum" { 32 } else { 64 })?;
    Ok(bytes[..len as usize]
        .iter()
        .map(|c| format!("{c:02x}"))
        .collect())
}

fn put(path: &Path, data: &[u8]) -> Result<()> {
    limit(data.len())?;
    let mut output = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(path)?;
    output.write_all(data)
}
fn hexdump(data: &[u8]) -> Result<String> {
    let mut out = String::new();
    for (n, block) in data.chunks(16).enumerate() {
        push(&mut out, &format!("{:08x} ", n * 16))?;
        for i in 0..16 {
            if i % 8 == 0 {
                push(&mut out, " ")?
            }
            if let Some(byte) = block.get(i) {
                push(&mut out, &format!("{byte:02x} "))?
            } else {
                push(&mut out, "   ")?
            }
        }
        push(&mut out, " |")?;
        for &c in block {
            out.push(if (32..=126).contains(&c) {
                c as char
            } else {
                '.'
            })
        }
        row(&mut out, "|")?
    }
    row(&mut out, &format!("{:08x}", data.len()))?;
    Ok(out)
}
fn octal(data: &[u8]) -> Result<usize> {
    let value = std::str::from_utf8(data)
        .map_err(|_| bad())?
        .trim_matches(['\0', ' ']);
    check(value.bytes().all(|b| matches!(b, b'0'..=b'7')))?;
    usize::from_str_radix(value, 8).map_err(|_| bad())
}
fn sum(header: &[u8]) -> usize {
    header
        .iter()
        .enumerate()
        .map(|(i, &b)| {
            if (148..156).contains(&i) {
                32
            } else {
                b as usize
            }
        })
        .sum()
}
fn member(name: &str) -> Result<()> {
    check(name.len() <= 99 && crate::files::valid(name))
}
fn pack(out: &mut Vec<u8>, name: &str, data: &[u8]) -> Result<()> {
    member(name)?;
    limit(out.len() + 512 + data.len().next_multiple_of(512) + 1024)?;
    let mut header = [0u8; 512];
    header[..name.len()].copy_from_slice(name.as_bytes());
    header[100..108].copy_from_slice(b"0000600\0");
    header[108..116].copy_from_slice(b"0000000\0");
    header[116..124].copy_from_slice(b"0000000\0");
    header[124..136].copy_from_slice(format!("{:011o}\0", data.len()).as_bytes());
    header[136..148].copy_from_slice(b"00000000000\0");
    header[156] = b'0';
    header[257..265].copy_from_slice(b"ustar\000");
    let checksum = sum(&header);
    header[148..156].copy_from_slice(format!("{checksum:06o}\0 ").as_bytes());
    out.extend_from_slice(&header);
    out.extend_from_slice(data);
    out.resize(out.len().next_multiple_of(512), 0);
    Ok(())
}
fn unpack(mut archive: &[u8]) -> Result<std::collections::BTreeMap<&str, &[u8]>> {
    check(archive.len() % 512 == 0)?;
    let mut files = std::collections::BTreeMap::new();
    loop {
        check(archive.len() >= 1024)?;
        let h = &archive[..512];
        if h.iter().all(|&b| b == 0) {
            check(archive.iter().all(|&b| b == 0))?;
            return Ok(files);
        }
        check(
            &h[257..262] == b"ustar"
                && matches!(h[156], 0 | b'0')
                && h[157..257].iter().all(|&b| b == 0)
                && h[345..].iter().all(|&b| b == 0)
                && octal(&h[148..156])? == sum(h),
        )?;
        let name = std::str::from_utf8(&h[..100])
            .map_err(|_| bad())?
            .trim_end_matches('\0');
        member(name)?;
        let n = octal(&h[124..136])?;
        check(n <= archive.len() - 512)?;
        check(files.insert(name, &archive[512..512 + n]).is_none())?;
        archive = &archive[512 + n.next_multiple_of(512)..];
    }
}
impl Shell<'_> {
    fn bytes(&self, name: &str) -> Result<Vec<u8>> {
        let mut data = Vec::new();
        File::open(self.path(name)?)?
            .take((LIMIT + 1) as u64)
            .read_to_end(&mut data)?;
        limit(data.len())?;
        Ok(data)
    }
    pub(super) fn binary(&self, cmd: &str, args: &[&str], stdin: &str) -> Result<String> {
        let mut out = String::new();
        match cmd {
            "hexdump" => {
                let files = args.strip_prefix(&["-C"]).unwrap_or(args);
                check(files.len() <= 1)?;
                if let [name] = files {
                    if *name != "-" {
                        return hexdump(&self.bytes(name)?);
                    }
                }
                return hexdump(stdin.as_bytes());
            }
            "sha256sum" | "sha512sum" | "b2sum" => {
                let mut total = 0;
                if let ["-c", source @ ..] = args {
                    check(source.len() <= 1)?;
                    let input = self.source(source, stdin)?;
                    check((1..=128).contains(&input.lines().count()))?;
                    for line in input.lines() {
                        let (expected, name) = line.split_once(' ').ok_or_else(bad)?;
                        let name = name.strip_prefix([' ', '*']).ok_or_else(bad)?;
                        let bytes = self.bytes(name)?;
                        total += bytes.len();
                        limit(total)?;
                        if !digest(cmd, &bytes)?.eq_ignore_ascii_case(expected) {
                            return Err(io::Error::other(format!("{name}: FAILED")));
                        }
                        row(&mut out, &format!("{name}: OK"))?;
                    }
                } else {
                    for &name in if args.is_empty() { &["-"][..] } else { args } {
                        let bytes = if name == "-" {
                            stdin.as_bytes().to_vec()
                        } else {
                            self.bytes(name)?
                        };
                        total += bytes.len();
                        limit(total)?;
                        row(&mut out, &format!("{}  {name}", digest(cmd, &bytes)?))?
                    }
                }
            }
            "gzip" | "gunzip" => {
                let ([file] | ["-k", file]) = args else {
                    return Err(bad());
                };
                let encode = cmd == "gzip";
                let name = if encode {
                    format!("{file}.gz")
                } else {
                    file.strip_suffix(".gz").ok_or_else(bad)?.to_owned()
                };
                let data = crate::files::gzip(&self.bytes(file)?, LIMIT, encode)?;
                put(&self.path(&name)?, &data)?;
            }
            "tar" => {
                let [mode, name, files @ ..] = args else {
                    return Err(bad());
                };
                let mode = mode.strip_prefix('-').unwrap_or(mode);
                match mode {
                    "czf" | "cf" => {
                        check(!files.is_empty())?;
                        let mut data = Vec::new();
                        let mut seen = std::collections::BTreeSet::new();
                        for &f in files {
                            check(seen.insert(f))?;
                            pack(&mut data, f, &self.bytes(f)?)?;
                        }
                        data.resize(data.len() + 1024, 0);
                        if mode == "czf" {
                            data = crate::files::gzip(&data, LIMIT, true)?
                        }
                        put(&self.path(name)?, &data)?
                    }
                    "xf" | "xzf" | "tf" | "tzf" if files.is_empty() => {
                        let mut data = self.bytes(name)?;
                        if mode.contains('z') || data.starts_with(&[0x1f, 0x8b]) {
                            data = crate::files::gzip(&data, LIMIT, false)?
                        }
                        let entries = unpack(&data)?;
                        if mode.starts_with('t') {
                            for path in entries.keys() {
                                row(&mut out, path)?
                            }
                        } else {
                            for path in entries.keys() {
                                check(!self.path(path)?.try_exists()?)?
                            }
                            for (path, bytes) in entries {
                                put(&self.path(path)?, bytes)?
                            }
                        }
                    }
                    _ => return Err(bad()),
                }
            }
            _ => return Err(bad()),
        }
        Ok(out)
    }
}

#[test]
fn reject_unsafe_tar() {
    let mut data = Vec::new();
    pack(&mut data, "input", b"abc").unwrap();
    data.resize(data.len() + 1024, 0);
    assert_eq!(unpack(&data).unwrap()["input"], b"abc");
    for (name, kind) in [
        ("../aa", b'0'),
        ("/root", b'0'),
        ("input", b'2'),
        ("input", b'1'),
        ("input", b'3'),
    ] {
        let mut evil = data.clone();
        evil[..5].copy_from_slice(name.as_bytes());
        evil[156] = kind;
        let checksum = sum(&evil[..512]);
        evil[148..156].copy_from_slice(format!("{checksum:06o}\0 ").as_bytes());
        assert!(unpack(&evil).is_err())
    }
    data[1] ^= 1;
    assert!(unpack(&data).is_err());
}

// SPDX-License-Identifier: MIT
//! Single-volume ZIP32. Parse both directories and local headers, treating
//! names as untrusted data. Only regular files and directories are emitted.
use super::*;
use std::{
    collections::BTreeSet,
    io::{Seek, SeekFrom},
    os::unix::fs::FileExt,
};
#[path = "files_zlib.rs"]
mod zlib;
pub(crate) use zlib::gzip;

const MAX_ITEMS: usize = 8192;
const MAX_CENTRAL: u64 = 4 << 20;
const MAX_EXPANDED: u64 = 32 << 30;
const MAX_ZIP: u64 = u32::MAX as u64 - 1;
const LOCAL: &[u8; 4] = b"PK\x03\x04";
const CENTRAL: &[u8; 4] = b"PK\x01\x02";
const END: &[u8; 4] = b"PK\x05\x06";

fn word(b: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([b[i], b[i + 1]])
}
fn dword(b: &[u8], i: usize) -> u32 {
    u32::from_le_bytes(b[i..i + 4].try_into().unwrap())
}
fn check_zip(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(error(74))
    }
}
fn cap(ok: bool) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(error(27))
    }
}

struct Member {
    path: String,
    directory: bool,
    method: u16,
    offset: u64,
    bytes: u64,
    packed: u64,
    crc: u32,
}
struct Archive {
    files: Vec<Member>,
    dirs: BTreeSet<String>,
    bytes: u64,
}
fn central(f: &File, size: u64) -> io::Result<(u64, usize, Vec<u8>)> {
    directory(f,size,false)
}
fn directory(f:&File,size:u64,metadata_only:bool)->io::Result<(u64,usize,Vec<u8>)>{
    cap(size <= MAX_ZIP)?;
    check_zip(size >= 22)?;
    let mut tail = vec![0; size.min(65535 + 22) as usize];
    let start = size - tail.len() as u64;
    f.read_exact_at(&mut tail, start)?;
    let i = (0..=tail.len() - 22)
        .rev()
        .find(|&i| &tail[i..i + 4] == END && i + 22 + word(&tail, i + 20) as usize == tail.len())
        .ok_or_else(|| error(74))?;
    let end = &tail[i..];
    let count = word(end, 10) as usize;
    let len = dword(end, 12) as u64;
    let offset = dword(end, 16) as u64;
    let mut pos=start+i as u64;
    if metadata_only && i>=76 && pos==offset+len+76 {
        let r=&tail[i-76..i];
        let long=|n:usize|u64::from_le_bytes(r[n..n+8].try_into().unwrap());
        check_zip(&r[..4]==b"PK\x06\x06" && long(4)==44 && long(16)==0 &&
            long(24)==count as u64 && long(32)==count as u64 && long(40)==len && long(48)==offset &&
            &r[56..60]==b"PK\x06\x07" && dword(r,60)==0 && long(64)==offset+len && dword(r,72)==1)?;
        pos-=76;
    }
    check_zip(
        dword(end, 4) == 0 && word(end, 8) as usize == count && offset + len == pos,
    )?;
    cap(count <= MAX_ITEMS && len <= MAX_CENTRAL)?;
    let mut bytes = vec![0; len as usize];
    f.read_exact_at(&mut bytes, offset)?;
    Ok((offset, count, bytes))
}

fn parse(job: &Job, f: &File, size: u64) -> io::Result<Archive> {
    let (end, count, data) = central(f, size)?;
    let mut archive = Archive {
        files: Vec::new(),
        dirs: BTreeSet::new(),
        bytes: 0,
    };
    let mut names = BTreeSet::new();
    let mut ranges = Vec::new();
    let mut memory = 0usize;
    let mut row = &data[..];
    for _ in 0..count {
        advance(job, 0)?;
        check_zip(row.len() >= 46 && &row[..4] == CENTRAL && word(row, 34) == 0)?;
        let flags = word(row, 8);
        let method = word(row, 10);
        let crc = dword(row, 16);
        let packed = dword(row, 20) as u64;
        let bytes = dword(row, 24) as u64;
        let name_len = word(row, 28) as usize;
        let next = 46 + name_len + word(row, 30) as usize + word(row, 32) as usize;
        let mode = word(row, 40) & 0xf000;
        let start = dword(row, 42) as u64;
        check_zip(
            next <= row.len()
                && flags & !0x080e == 0
                && (method == 8 || method == 0 && packed == bytes),
        )?;
        let raw = &row[46..46 + name_len];
        let name = std::str::from_utf8(raw).map_err(|_| error(74))?;
        let directory = name.ends_with('/');
        let path = name.strip_suffix('/').unwrap_or(name);
        check_zip(
            path.len() <= 4095
                && !path.contains(':')
                && path.split('/').all(valid)
                && path.split('/').count() <= 64
                && names.insert(path.to_owned()),
        )?;
        if directory {
            check_zip(bytes == 0 && packed == 0 && crc == 0 && matches!(mode, 0 | 0x4000))?;
        } else {
            check_zip(matches!(mode, 0 | 0x8000) && row[38] & 0x10 == 0)?;
        }
        for (i, _) in name.match_indices('/') {
            if archive.dirs.insert(name[..i].to_owned()) {
                memory += i + 64;
                cap(memory <= 8 << 20 && archive.dirs.len() <= 16384)?;
            }
        }
        let mut local = [0; 30];
        f.read_exact_at(&mut local, start)?;
        check_zip(
            &local[..4] == LOCAL
                && word(&local, 6) == flags
                && word(&local, 8) == method
                && word(&local, 26) as usize == name_len,
        )?;
        let mut actual = vec![0; name_len];
        f.read_exact_at(&mut actual, start + 30)?;
        check_zip(actual == raw)?;
        let offset = start + 30 + name_len as u64 + word(&local, 28) as u64;
        let mut finish = offset + packed;
        if flags & 8 == 0 {
            check_zip(local[14..26] == row[16..28])?;
        } else {
            let mut descriptor = [0; 16];
            f.read_exact_at(&mut descriptor, finish)?;
            let shift = if descriptor[..4] == *b"PK\x07\x08" {
                4
            } else {
                0
            };
            check_zip(descriptor[shift..shift + 12] == row[16..28])?;
            finish += (12 + shift) as u64;
        }
        check_zip(finish <= end)?;
        ranges.push((start, finish));
        archive.bytes += bytes;
        cap(archive.bytes <= MAX_EXPANDED)?;
        archive.files.push(Member {
            path: path.to_owned(),
            directory,
            method,
            offset,
            bytes,
            packed,
            crc,
        });
        row = &row[next..];
    }
    ranges.sort_unstable();
    check_zip(
        row.is_empty()
            && ranges.windows(2).all(|v| v[0].1 <= v[1].0)
            && archive
                .files
                .iter()
                .all(|m| m.directory || !archive.dirs.contains(&m.path)),
    )?;
    Ok(archive)
}

pub(super) fn read(
    job: &Job,
    mut f: File,
    stamp: Stamp,
    dir: &File,
    leaf: &CStr,
    extract: bool,
) -> io::Result<Option<String>> {
    let archive = parse(job, &f, stamp.size)?;
    stamp.verify(&f)?;
    if !extract {
        let mut lines = String::new();
        for entry in archive.files {
            if lines.len() + entry.path.len() + 32 > 31000 {
                lines.push_str("…\n");
                break;
            }
            lines.push_str(&format!(
                "{}{}\t{}\n",
                entry.path,
                if entry.directory { "/" } else { "" },
                entry.bytes
            ));
        }
        if lines.starts_with("RGB\t") {
            lines.insert(0, ' ');
        }
        return Ok(Some(lines));
    }
    let nodes = 1 + archive.files.len() + archive.dirs.len();
    space(dir, archive.bytes, nodes as u64)?;
    tools::absent(dir, leaf)?;
    job.lock().unwrap().total = archive.bytes;
    let partial = tools::temporary()?;
    let tmp = name(&partial)?;
    mkdir(dir, &partial)?;
    let root = open(dir, &partial, DIR)?;
    let result = (|| {
        for d in &archive.dirs {
            advance(job, 0)?;
            mkdir(&root, d)?;
        }
        for entry in archive.files.iter().filter(|e| !e.directory) {
            advance(job, 0)?;
            f.seek(SeekFrom::Start(entry.offset))?;
            let mut out = open(&root, &entry.path, CREATE)?;
            let (crc, n) = if entry.method == 0 {
                (
                    zlib::stored(job, &mut f, &mut out, entry.bytes)?,
                    entry.bytes,
                )
            } else {
                zlib::stream(job, &mut f, &mut out, entry.packed, entry.bytes, false)?
            };
            check_zip(n == entry.bytes && crc == entry.crc)?;
            out.sync_all()?;
            parent(&root, &entry.path)?.0.sync_all()?;
        }
        stamp.verify(&f)?;
        root.sync_all()?;
        advance(job, 0)?;
        Stamp::new(&root.metadata()?)?.verify(&open(dir, &partial, DIR)?)?;
        rename(dir, &tmp, dir, leaf)?;
        Ok(None)
    })();
    if result.is_err() {
        // Only the fresh, mode-0700 staging tree owned by this operation.
        if let Ok(current) = open(dir, &partial, DIR) {
            if Stamp::new(&root.metadata()?)?.verify(&current).is_ok() {
                let _ = fs::remove_dir_all(Path::new(&handle(dir)).join(&partial));
            }
        }
    }
    result
}

fn put16(dst: &mut [u8], i: usize, n: u16) {
    dst[i..i + 2].copy_from_slice(&n.to_le_bytes());
}
fn put32(dst: &mut [u8], i: usize, n: u32) {
    dst[i..i + 4].copy_from_slice(&n.to_le_bytes());
}
pub(super) fn create(
    job: &Job,
    root: File,
    path: String,
    stamp: Stamp,
    dir: &File,
    leaf: &CStr,
) -> io::Result<()> {
    let mut plan = Plan::default();
    let output = path.rsplit('/').next().unwrap().to_owned();
    plan.add(
        job,
        &root,
        Entry {
            index: 0,
            path,
            output,
            stamp,
        },
        0,
    )?;
    let count = plan.entries.len();
    let mut overhead = 22u64;
    let mut central_size = 0;
    for e in &plan.entries {
        let n = e.output.len() as u64 + u64::from(e.stamp.dir);
        cap(n <= 4095 && !e.output.contains(':') && e.output.split('/').count() <= 64)?;
        central_size += 46 + n;
        overhead += 30 + 46 + n * 2 + 64;
    }
    let max = plan
        .bytes
        .saturating_add(plan.bytes / 100)
        .saturating_add(overhead);
    cap(count <= MAX_ITEMS && central_size <= MAX_CENTRAL && max <= MAX_ZIP)?;
    space(dir, max, 1)?;
    job.lock().unwrap().total = plan.bytes;
    tools::publish(job, dir, leaf, |out| {
        let mut index = Vec::with_capacity(central_size as usize);
        for e in &plan.entries {
            advance(job, 0)?;
            let pin = open(&root, &e.path, PATH)?;
            e.stamp.verify(&pin)?;
            let mut name = e.output.clone();
            let directory = e.stamp.dir;
            if directory {
                name.push('/');
            }
            let offset = out.stream_position()?;
            let mut local = [0; 30];
            local[..4].copy_from_slice(LOCAL);
            put16(&mut local, 4, 20);
            put16(&mut local, 6, 0x800); // UTF-8
            put16(&mut local, 8, if directory { 0 } else { 8 });
            put16(&mut local, 12, 0x21); // DOS epoch
            put16(&mut local, 26, name.len() as u16);
            out.write_all(&local)?;
            out.write_all(name.as_bytes())?;
            if !directory {
                let mut input = File::open(handle(&pin))?;
                let (crc, packed) =
                    zlib::stream(job, &mut input, out, e.stamp.size, max - offset, true)?;
                e.stamp.verify(&input)?;
                put32(&mut local, 14, crc);
                put32(&mut local, 18, packed as u32);
                put32(&mut local, 22, e.stamp.size as u32);
                out.write_all_at(&local, offset)?;
            }
            cap(out.stream_position()? <= max)?;
            let mut row = [0; 46];
            row[..4].copy_from_slice(CENTRAL);
            put16(&mut row, 4, 0x0314);
            row[6..32].copy_from_slice(&local[4..30]);
            put32(
                &mut row,
                38,
                if directory { 0x41c00010 } else { 0x81800000 },
            );
            put32(&mut row, 42, offset as u32);
            index.extend_from_slice(&row);
            index.extend_from_slice(name.as_bytes());
        }
        let offset = out.stream_position()?;
        let mut end = [0; 22];
        end[..4].copy_from_slice(END);
        put16(&mut end, 8, count as u16);
        put16(&mut end, 10, count as u16);
        put32(&mut end, 12, index.len() as u32);
        put32(&mut end, 16, offset as u32);
        out.write_all(&index)?;
        out.write_all(&end)?;
        for entry in &plan.entries {
            entry.stamp.verify(&open(&root, &entry.path, PATH)?)?;
        }
        Ok(())
    })
}

// Metadata-only reader for mixed ZIP32/ZIP64 fastboot bundles. No image
// extraction here. The manifest and flash plan themselves must be ZIP32.
pub(crate) fn fastboot_fields(f:&File)->io::Result<(String,String)> {
    let (end,count,data)=directory(f,f.metadata()?.len(),true)?;
    cap(count<=128)?;
    let mut tail=&data[..];
    let mut result=[None,None];
    let mut names=BTreeSet::new();
    for _ in 0..count {
        let row=tail;
        check_zip(row.len()>=46 && &row[..4]==CENTRAL && word(row,34)==0)?;
        let n=word(row,28) as usize;
        let next=46+n+word(row,30) as usize+word(row,32) as usize;
        check_zip(next<=row.len() && n>0 && n<=128)?;
        let name=&row[46..46+n];
        check_zip(names.insert(name) && name.iter().all(|v|v.is_ascii_alphanumeric() || b"._-".contains(v)))?;
        tail=&row[next..];
        let idx=match name { b"manifest.json"=>0,b"fastboot-info.txt"=>1,_=>continue };
        let (packed,size)=(dword(row,20) as usize,dword(row,24) as usize);
        let start=dword(row,42) as u64;
        cap(packed<=256*1024 && size<=256*1024)?;
        let mut header=[0u8;30];
        f.read_exact_at(&mut header,start)?;
        check_zip(&header[..4]==b"PK\x03\x04" && word(row,8)&!0x806==0 &&
            header[6..10]==row[8..12] && word(&header,26) as usize==n &&
            header[14..18]==row[16..20])?;
        let mut actual=vec![0;n];
        f.read_exact_at(&mut actual,start+30)?;
        let pos=start+30+n as u64+word(&header,28) as u64;
        check_zip(actual==name && pos+packed as u64<=end)?;
        let mut compressed=vec![0;packed];
        f.read_exact_at(&mut compressed,pos)?;
        let bytes=zlib::metadata(&compressed,size,word(row,10),dword(row,16))?;
        result[idx]=Some(String::from_utf8(bytes).map_err(|_|error(74))?);
    }
    check_zip(tail.is_empty())?;
    let [manifest,plan]=result;
    Ok((manifest.ok_or_else(||error(74))?,plan.ok_or_else(||error(74))?))
}

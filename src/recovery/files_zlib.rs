// SPDX-License-Identifier: MIT
//! Raw DEFLATE streams in a ZIP container. Keep z_stream at a stable address
//! for the lifetime of zlib's internal state.
use super::*;
use std::ffi::c_void;

#[repr(C)]
#[derive(Default)]
struct Stream {
    next_in: *const u8,
    avail_in: u32,
    total_in: usize,
    next_out: *mut u8,
    avail_out: u32,
    total_out: usize,
    msg: *mut c_char,
    state: *mut c_void,
    alloc: *mut c_void,
    free: *mut c_void,
    opaque: *mut c_void,
    data_type: i32,
    adler: usize,
    reserved: usize,
}
unsafe extern "C" {
    fn crc32(crc: usize, bytes: *const u8, len: u32) -> usize;
    fn zlibVersion() -> *const c_char;
    fn deflateInit2_(
        s: *mut Stream,
        level: i32,
        method: i32,
        window: i32,
        mem: i32,
        strategy: i32,
        version: *const c_char,
        size: i32,
    ) -> i32;
    fn inflateInit2_(s: *mut Stream, window: i32, version: *const c_char, size: i32) -> i32;
    fn deflate(s: *mut Stream, flush: i32) -> i32;
    fn inflate(s: *mut Stream, flush: i32) -> i32;
    fn deflateEnd(s: *mut Stream) -> i32;
    fn inflateEnd(s: *mut Stream) -> i32;
}
fn update(crc: usize, data: &[u8]) -> usize {
    unsafe { crc32(crc, data.as_ptr(), data.len() as u32) }
}

// The shell accepts a single bounded gzip member. Reject trailing members,
// truncated streams and outputs that would exceed its response budget.
pub(crate) fn gzip(input: &[u8], limit: usize, encode: bool) -> io::Result<Vec<u8>> {
    codec(input, limit, encode, 31)
}
fn codec(input: &[u8], limit: usize, encode: bool, window: i32) -> io::Result<Vec<u8>> {
    if limit > 16 << 20 || input.len() > 16 << 20 {
        return Err(error(27));
    }
    let mut output = vec![0; limit + 1];
    let mut z = Stream {
        next_in: input.as_ptr(),
        avail_in: input.len() as u32,
        next_out: output.as_mut_ptr(),
        avail_out: output.len() as u32,
        ..Default::default()
    };
    let size = std::mem::size_of::<Stream>() as i32;
    let rc = unsafe {
        if encode {
            deflateInit2_(&mut z, 6, 8, 31, 8, 0, zlibVersion(), size)
        } else {
            inflateInit2_(&mut z, window, zlibVersion(), size)
        }
    };
    if rc != 0 {
        return Err(error(5));
    }
    let status = unsafe {
        if encode {
            let n = deflate(&mut z, 4);
            deflateEnd(&mut z);
            n
        } else {
            let n = inflate(&mut z, 4);
            inflateEnd(&mut z);
            n
        }
    };
    if z.total_out > limit {
        return Err(error(27));
    }
    if status != 1 || z.avail_in != 0 {
        return Err(error(74));
    }
    output.truncate(z.total_out);
    Ok(output)
}
pub(super) fn stored(job: &Job, input: &mut File, out: &mut File, mut len: u64) -> io::Result<u32> {
    let mut block = vec![0; 64 << 10];
    let mut crc = 0;
    while len > 0 {
        let n = len.min(block.len() as u64) as usize;
        input.read_exact(&mut block[..n])?;
        crc = update(crc, &block[..n]);
        out.write_all(&block[..n])?;
        advance(job, n as u64)?;
        len -= n as u64;
    }
    Ok(crc as u32)
}
pub(super) fn stream(
    job: &Job,
    input: &mut File,
    out: &mut File,
    mut len: u64,
    limit: u64,
    encode: bool,
) -> io::Result<(u32, u64)> {
    let mut z = Stream::default();
    let size = std::mem::size_of::<Stream>() as i32;
    let rc = unsafe {
        if encode {
            deflateInit2_(&mut z, 6, 8, -15, 8, 0, zlibVersion(), size)
        } else {
            inflateInit2_(&mut z, -15, zlibVersion(), size)
        }
    };
    if rc != 0 {
        return Err(error(5));
    }
    let mut block = vec![0; 64 << 10];
    let mut buffer = vec![0; 64 << 10];
    let mut crc = 0;
    let result = (|| loop {
        if z.avail_in == 0 && len > 0 {
            let n = len.min(block.len() as u64) as usize;
            input.read_exact(&mut block[..n])?;
            if encode {
                crc = update(crc, &block[..n]);
            }
            z.next_in = block.as_ptr();
            z.avail_in = n as u32;
            len -= n as u64;
        }
        z.next_out = buffer.as_mut_ptr();
        z.avail_out = buffer.len() as u32;
        let before = z.avail_in;
        let status = unsafe {
            if encode {
                deflate(&mut z, if len == 0 { 4 } else { 0 })
            } else {
                inflate(&mut z, 0)
            }
        };
        if !(0..=1).contains(&status) || z.total_out as u64 > limit {
            return Err(error(74));
        }
        let n = buffer.len() - z.avail_out as usize;
        if !encode {
            crc = update(crc, &buffer[..n]);
        }
        out.write_all(&buffer[..n])?;
        advance(
            job,
            if encode {
                (before - z.avail_in) as u64
            } else {
                n as u64
            },
        )?;
        if status == 1 {
            if z.avail_in != 0 || len != 0 {
                return Err(error(74));
            }
            return Ok((crc as u32, z.total_out as u64));
        }
        if n == 0 && z.avail_in == before {
            return Err(error(74));
        }
    })();
    unsafe {
        if encode {
            deflateEnd(&mut z);
        } else {
            inflateEnd(&mut z);
        }
    }
    result
}

pub(super) fn metadata(data: &[u8], length: usize, method: u16, crc: u32) -> io::Result<Vec<u8>> {
    let bytes = match method {
        0 => data.to_vec(),
        8 => codec(data, length, false, -15)?,
        _ => return Err(error(74)),
    };
    if bytes.len() != length || update(0, &bytes) as u32 != crc {
        return Err(error(74));
    }
    Ok(bytes)
}

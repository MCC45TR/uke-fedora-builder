// SPDX-License-Identifier: MIT
//! UKEENC01, OpenSSL scrypt + AES-256-GCM. The entire fixed header is AAD.
//! Password and derived key are never part of a filename, argv or log.
use super::*;
use std::{ffi::c_void, io::Seek, ptr::null_mut};

type Ptr = *mut c_void;
unsafe extern "C" {
    fn RAND_bytes(output: *mut u8, len: i32) -> i32;
    fn OPENSSL_cleanse(buf: Ptr, len: usize);
    fn EVP_PBE_scrypt(
        password: *const c_char,
        len: usize,
        salt: *const u8,
        saltlen: usize,
        n: u64,
        r: u64,
        p: u64,
        maxmem: u64,
        key: *mut u8,
        keylen: usize,
    ) -> i32;
    fn EVP_CIPHER_CTX_new() -> Ptr;
    fn EVP_CIPHER_CTX_free(ctx: Ptr);
    fn EVP_aes_256_gcm() -> Ptr;
    fn EVP_CipherInit_ex(
        ctx: Ptr,
        cipher: Ptr,
        engine: Ptr,
        key: *const u8,
        iv: *const u8,
        enc: i32,
    ) -> i32;
    fn EVP_CipherUpdate(ctx: Ptr, out: *mut u8, written: *mut i32, buf: *const u8, len: i32)
        -> i32;
    fn EVP_CipherFinal_ex(ctx: Ptr, out: *mut u8, written: *mut i32) -> i32;
    fn EVP_CIPHER_CTX_ctrl(ctx: Ptr, kind: i32, len: i32, data: Ptr) -> i32;
}

pub(super) fn wipe(bytes: &mut [u8]) {
    unsafe { OPENSSL_cleanse(bytes.as_mut_ptr().cast(), bytes.len()) };
}
pub(super) fn random(bytes: &mut [u8]) -> io::Result<()> {
    let n = i32::try_from(bytes.len()).map_err(|_| error(27))?;
    ok(unsafe { RAND_bytes(bytes.as_mut_ptr(), n) })
}
pub(super) struct Secret(pub Vec<u8>);
impl Drop for Secret {
    fn drop(&mut self) {
        wipe(&mut self.0);
    }
}
struct Cipher(Ptr);
impl Drop for Cipher {
    fn drop(&mut self) {
        unsafe {
            EVP_CIPHER_CTX_free(self.0);
        }
    }
}
fn ok(n: i32) -> io::Result<()> {
    if n == 1 {
        Ok(())
    } else {
        Err(error(5))
    }
}
const MAGIC: &[u8; 8] = b"UKEENC01";
const HEADER: usize = 8 + 16 + 12;
const OVERHEAD: u64 = HEADER as u64 + 16;
const MAX: u64 = 32 << 30; // Below the single-invocation GCM length bound.

pub(super) fn run(
    job: &Job,
    mut input: File,
    stamp: Stamp,
    dest: &File,
    leaf: &CStr,
    password: Secret,
    encrypt: bool,
) -> io::Result<()> {
    let size = if encrypt {
        stamp.size
    } else {
        stamp.size.checked_sub(OVERHEAD).ok_or_else(|| error(74))?
    };
    if size > MAX {
        return Err(error(27));
    }
    let target = if encrypt { size + OVERHEAD } else { size };
    space(dest, target, 1)?;
    let mut header = [0u8; HEADER];
    if encrypt {
        header[..8].copy_from_slice(MAGIC);
        random(&mut header[8..])?;
    } else {
        input.read_exact(&mut header)?;
        if &header[..8] != MAGIC {
            return Err(error(74));
        }
    }
    let key = derive(&password.0, &header)?;
    drop(password);
    advance(job, 0)?;
    job.lock().unwrap().total = if encrypt { size } else { size * 2 };
    // Authenticate before creating even the temporary plaintext file. The
    // second pass authenticates again to catch changes during the operation.
    if !encrypt {
        cipher(
            Some(job),
            &mut input,
            &mut io::sink(),
            &key,
            &header,
            size,
            false,
        )?;
        stamp.verify(&input)?;
        input.rewind()?;
        let mut repeated = [0; HEADER];
        input.read_exact(&mut repeated)?;
        if repeated != header {
            return Err(error(STALE));
        }
    }
    tools::publish(job, dest, leaf, |out| {
        if encrypt {
            out.write_all(&header)?;
        }
        cipher(Some(job), &mut input, out, &key, &header, size, encrypt)?;
        stamp.verify(&input)?;
        if out.metadata()?.len() != target {
            return Err(error(5));
        }
        Ok(())
    })
}

fn cipher(
    job: Option<&Job>,
    input: &mut dyn Read,
    out: &mut dyn Write,
    key: &Secret,
    header: &[u8],
    mut left: u64,
    encrypt: bool,
) -> io::Result<()> {
    let ctx = Cipher(unsafe { EVP_CIPHER_CTX_new() });
    if ctx.0.is_null() {
        return Err(error(12));
    }
    let mut written = 0;
    unsafe {
        ok(EVP_CipherInit_ex(
            ctx.0,
            EVP_aes_256_gcm(),
            null_mut(),
            key.0.as_ptr(),
            header[24..HEADER].as_ptr(),
            encrypt as i32,
        ))?;
        ok(EVP_CipherUpdate(
            ctx.0,
            null_mut(),
            &mut written,
            header.as_ptr(),
            header.len() as i32,
        ))?;
    }
    let mut plain = Secret(vec![0; 256 << 10]);
    let mut result = Secret(vec![0; plain.0.len() + 16]);
    while left > 0 {
        let n = left.min(plain.0.len() as u64) as usize;
        input.read_exact(&mut plain.0[..n])?;
        ok(unsafe {
            EVP_CipherUpdate(
                ctx.0,
                result.0.as_mut_ptr(),
                &mut written,
                plain.0.as_ptr(),
                n as i32,
            )
        })?;
        if written != n as i32 {
            return Err(error(5));
        }
        out.write_all(&result.0[..n])?;
        if let Some(job) = job {
            advance(job, n as u64)?;
        }
        left -= n as u64;
    }
    let mut tag = [0; 16];
    if !encrypt {
        input.read_exact(&mut tag)?;
        ok(unsafe { EVP_CIPHER_CTX_ctrl(ctx.0, 0x11, 16, tag.as_mut_ptr().cast()) })?;
    }
    if unsafe { EVP_CipherFinal_ex(ctx.0, result.0.as_mut_ptr(), &mut written) } != 1
        || written != 0
    {
        return Err(error(74));
    }
    if encrypt {
        ok(unsafe { EVP_CIPHER_CTX_ctrl(ctx.0, 0x10, 16, tag.as_mut_ptr().cast()) })?;
        out.write_all(&tag)?;
    }
    Ok(())
}

fn derive(password: &[u8], header: &[u8]) -> io::Result<Secret> {
    let mut key = Secret(vec![0; 32]);
    ok(unsafe {
        EVP_PBE_scrypt(
            password.as_ptr().cast(),
            password.len(),
            header[8..24].as_ptr(),
            16,
            1 << 17,
            8,
            1,
            144 << 20,
            key.0.as_mut_ptr(),
            32,
        )
    })?;
    Ok(key)
}

// Distinct domain for fixed-size partition images. Bind the canonical USB
// basename (including slot and generation) as additional authenticated data.
pub(crate) const IMAGE_OVERHEAD: u64 = OVERHEAD;
pub(crate) fn image(
    input: &mut dyn Read,
    out: &mut dyn Write,
    password: &str,
    name: &str,
    size: u64,
    encrypt: bool,
) -> io::Result<()> {
    if name.len() > 128 || size > MAX {
        return Err(error(27));
    }
    let mut header = vec![0; HEADER];
    if encrypt {
        header[..8].copy_from_slice(b"UKERAW01");
        random(&mut header[8..])?;
        out.write_all(&header)?;
    } else {
        input.read_exact(&mut header)?;
        if &header[..8] != b"UKERAW01" {
            return Err(error(74));
        }
    }
    let key = derive(password.as_bytes(), &header)?;
    header.extend_from_slice(name.as_bytes());
    cipher(None, input, out, &key, &header, size, encrypt)
}

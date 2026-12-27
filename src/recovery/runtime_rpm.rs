// SPDX-License-Identifier: MIT
//! Verify the detached Fedora COPR header using the public keys pinned in
//! the boot archive. Only the binary v4 RSA/SHA256 profile used by these
//! repositories is accepted. No RPM scriptlets, rpmdb or network at boot.
use super::{adsp, compose::RUNTIME};
use std::{ffi::c_void, io, ptr};

type Handle = *mut c_void;
#[link(name = "crypto")]
unsafe extern "C" {
    fn BIO_new_mem_buf(data: *const u8, len: i32) -> Handle;
    fn BIO_free(b: Handle) -> i32;
    fn PEM_read_bio_PUBKEY(b: Handle, out: *mut Handle, cb: Handle, user: Handle) -> Handle;
    fn EVP_PKEY_free(p: Handle);
    fn EVP_MD_CTX_new() -> Handle;
    fn EVP_MD_CTX_free(ctx: Handle);
    fn EVP_sha256() -> Handle;
    fn EVP_DigestVerifyInit(
        ctx: Handle,
        pctx: *mut Handle,
        md: Handle,
        engine: Handle,
        key: Handle,
    ) -> i32;
    fn EVP_DigestVerify(ctx: Handle, sig: *const u8, n: usize, msg: *const u8, len: usize) -> i32;
}
const DEV:&[u8]=b"-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAtFgJAhHzAPTKfKtIDfx4\noaZw16gTvsXpcmcqtl8WEh+gYkJbORAcI0i3FOfkUbhpu3ov4pVSoT7PaYYgZKII\nCmYqcbKA0W0yHIb2EwvBkv9T4/G3+/qUNIqKVXnjeH83FGspwW6evYvAIDax9rt+\ncnQiA3s3JRQf0jZ5jeA8Q9H8WfOUZ4jzlTbKGDImJb7mEOLOu5KUDP416JnCIW1+\no2hWGsOH7o2mTLaULkilYF2r5VEyK9P8JaCvql6fe+q2UQyh/y0g4eOLFhRwUGwi\n0KeAc/Ejg+PpQf144PIGc0M33NPSE5s3wCUxylrl5OcJcQSOYm/CHGWhMb7a2yH1\n4wIDAQAB\n-----END PUBLIC KEY-----\n";
const STABLE:&[u8]=b"-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA1h6dO4L6E52be+amXfDE\ncd7lLW9Cejo6VpQKEfhfXubM1qy0/T0qCgQpC1WGz109wlcgun0BSjvz1yPXnQfs\nAZNLizRkpgcVo6bGMc4WybMPXkiBhSscQ5rLdv3A3p9j9Lyafsz5Sx50UOJu7mBB\nw8G7HJ/5y9ia0Z7dDj01wiXfPfsfvOPy9HnL9TChh0v+KRjNUmQBTlTKCN+gBj83\niowuwPjW1ffsc3mP4+ABxXikogYgY7MDWRDHJB8Qt3McU8ATSyEwy0RwrKIfqvsi\n0DNM3V8nuZyupvrvSm8liXz9YuoZ8m491jBchwlzdsP2VbIvkWmmLvqJ4yO2DgjJ\nQQIDAQAB\n-----END PUBLIC KEY-----\n";
fn verify(key: &[u8], msg: &[u8], signature: &[u8; 256]) -> bool {
    unsafe {
        let bio = BIO_new_mem_buf(key.as_ptr(), key.len() as i32);
        if bio.is_null() {
            return false;
        }
        let p = PEM_read_bio_PUBKEY(bio, ptr::null_mut(), ptr::null_mut(), ptr::null_mut());
        BIO_free(bio);
        if p.is_null() {
            return false;
        }
        let ctx = EVP_MD_CTX_new();
        let ok = !ctx.is_null()
            && EVP_DigestVerifyInit(ctx, ptr::null_mut(), EVP_sha256(), ptr::null_mut(), p) == 1
            && EVP_DigestVerify(
                ctx,
                signature.as_ptr(),
                signature.len(),
                msg.as_ptr(),
                msg.len(),
            ) == 1;
        EVP_MD_CTX_free(ctx);
        EVP_PKEY_free(p);
        ok
    }
}
fn invalid() -> io::Error {
    io::Error::other("Unverified Recovery runtime or unsupported COPR header")
}
fn authentic(h: &[u8], s: &[u8]) -> bool {
    if !(32..=512 * 1024).contains(&h.len())
        || !(32..=287).contains(&s.len())
        || s[0] != 0x89
        || u16::from_be_bytes([s[1], s[2]]) as usize != s.len() - 3
        || s[3..11] != [4, 0, 1, 8, 0, 6, 5, 2]
        || s[15..19] != [0, 10, 9, 16]
    {
        return false;
    }
    let key = match &s[19..27] {
        b"\x32\x3c\x18\x87\x19\x01\xf9\x8c" => DEV, // 67f63efd4602a9fc1d506c9f323c18871901f98c
        b"\x84\x4a\x29\x3e\x50\x68\xfa\xfe" => STABLE, // 30dfb81a724ce0762f9df77f844a293e5068fafe
        _ => return false,
    };
    let mut msg = b"\x8e\xad\xe8\x01\0\0\0\0".to_vec();
    msg.extend_from_slice(h);
    msg.extend_from_slice(&s[3..15]);
    msg.extend_from_slice(&[4, 255, 0, 0, 0, 12]);
    let bits = u16::from_be_bytes([s[29], s[30]]) as usize;
    if bits != (s.len() - 31) * 8 - s[31].leading_zeros() as usize || s[31] == 0 {
        return false;
    }
    let mut sig = [0; 256];
    sig[287 - s.len()..].copy_from_slice(&s[31..]);
    adsp::digest(&msg).is_some_and(|d| d.starts_with(&format!("{:02x}{:02x}", s[27], s[28])))
        && verify(key, &msg, &sig)
}
fn word(b: &[u8]) -> usize {
    u32::from_be_bytes(b[..4].try_into().unwrap()) as usize
}
fn metadata(h: &[u8]) -> Option<(&str, &str)> {
    let count = word(h.get(..4)?);
    let (idx, data) = h.get(8..)?.split_at_checked(count.checked_mul(16)?)?;
    if data.len() != word(&h[4..]) || count > 2048 {
        return None;
    }
    let tag = |id, ty| {
        let mut entries = idx.chunks_exact(16).filter(|t| word(t) == id);
        let t = entries.next()?;
        let n = word(&t[12..]);
        if entries.next().is_some() || word(&t[4..]) != ty || n == 0 || n > 4096 {
            return None;
        }
        Some((data.get(word(&t[8..])..)?, n))
    };
    let strings = |id, ty| {
        let (mut rest, n) = tag(id, ty)?;
        let mut values = Vec::new();
        for _ in 0..n {
            let l = rest.iter().position(|b| *b == 0)?;
            values.push(std::str::from_utf8(&rest[..l]).ok()?);
            rest = &rest[l + 1..];
        }
        Some(values)
    };
    let one = |id| match strings(id, 6)?.as_slice() {
        [value] => Some(*value),
        _ => None,
    };
    if one(1000)? != "uke-recoveryctl" || one(1022)? != "aarch64" {
        return None;
    }
    let (algo, n) = tag(5011, 4)?;
    if n != 1 || word(algo.get(..4)?) != 8 {
        return None;
    }
    let names = strings(1117, 8)?;
    let dirs = strings(1118, 8)?;
    let digests = strings(1035, 8)?;
    let (indices, n) = tag(1116, 4)?;
    if n != names.len() || digests.len() != n {
        return None;
    }
    let mut digest = None;
    for (i, raw) in indices.get(..4 * n)?.chunks_exact(4).enumerate() {
        let dir = dirs.get(word(raw))?;
        if format!("{dir}{}", names[i]) == RUNTIME && digest.replace(digests[i]).is_some() {
            return None;
        }
    }
    Some((one(1001)?, digest?))
}
pub(super) type Version = [u32; 3];
pub(super) fn version(s: &str) -> io::Result<Version> {
    let mut parts = s.split('.');
    let mut v = [0; 3];
    for n in &mut v {
        let p = parts.next().ok_or_else(invalid)?;
        *n = p.parse().map_err(|_| invalid())?;
        if n.to_string() != p {
            return Err(invalid());
        }
    }
    if parts.next().is_some() {
        return Err(invalid());
    }
    Ok(v)
}
pub(super) fn check(h: &[u8], s: &[u8], runtime: &[u8]) -> io::Result<Version> {
    if !authentic(h, s) {
        return Err(invalid());
    }
    let (v, expected) = metadata(h).ok_or_else(invalid)?;
    if adsp::digest(runtime).as_deref() != Some(expected) {
        return Err(invalid());
    }
    version(v)
}
#[test]
fn exact_version_and_reject_incomplete_headers() {
    assert!(version("3.22.0").unwrap() > version("3.9.0").unwrap());
    for v in ["3.2", "3.22.0.1", "03.1.0", "1.2.-3"] {
        assert!(version(v).is_err())
    }
    for n in 0..300 {
        let bytes = vec![255; n];
        assert!(check(&bytes, &bytes, &[]).is_err());
        assert!(metadata(&bytes).is_none());
    }
}

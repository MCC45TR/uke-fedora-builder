// SPDX-License-Identifier: MIT
//! Bounded, passive previews. Decode PNG in the unprivileged worker only.
use super::*;
use std::{ffi::c_void, fmt::Write as _};

#[repr(C)]
#[derive(Default)]
struct Png {
    opaque: *mut c_void,
    version: u32,
    width: u32,
    height: u32,
    format: u32,
    flags: u32,
    colors: u32,
    status: u32,
    message: [u32; 16],
}
#[link(name = "libpng16.so.16", kind = "dylib", modifiers = "+verbatim")]
unsafe extern "C" {
    fn png_image_begin_read_from_memory(p: *mut Png, data: *const u8, len: usize) -> i32;
    fn png_image_finish_read(
        p: *mut Png,
        bg: *const u8,
        pixels: *mut u8,
        stride: i32,
        map: *mut u8,
    ) -> i32;
    fn png_image_free(p: *mut Png);
}
impl Drop for Png {
    fn drop(&mut self) {
        unsafe { png_image_free(self) };
    }
}
fn thumbnail(bytes: &[u8]) -> io::Result<String> {
    let mut image = Png {
        version: 1,
        ..Png::default()
    };
    if unsafe { png_image_begin_read_from_memory(&mut image, bytes.as_ptr(), bytes.len()) } == 0 {
        return Err(error(74));
    }
    let (w, h) = (image.width as usize, image.height as usize);
    if w == 0 || h == 0 || w > 16384 || h > 16384 || w * h > 16_777_216 {
        return Err(error(27));
    }
    image.format = 3; // PNG_FORMAT_RGBA, 8 bits per component
    let mut pixels = vec![0; w * h * 4];
    if unsafe {
        png_image_finish_read(
            &mut image,
            std::ptr::null(),
            pixels.as_mut_ptr(),
            0,
            std::ptr::null_mut(),
        )
    } == 0
    {
        return Err(error(74));
    }
    Ok(rgba(w, h, &pixels))
}
pub(super) fn rgba(w: usize, h: usize, pixels: &[u8]) -> String {
    let scale = w.max(h).max(192);
    let (tw, th) = ((w * 192 / scale).max(1), (h * 192 / scale).max(1));
    let mut result = format!("RGB\t{tw}\t{th}\n");
    result.reserve(tw * th * 6);
    for y in 0..th {
        for x in 0..tw {
            let i = ((y * h / th) * w + x * w / tw) * 4;
            let alpha = pixels[i + 3] as u32;
            for &c in &pixels[i..i + 3] {
                let v = (c as u32 * alpha + (255 - alpha) * 255) / 255;
                write!(result, "{v:02x}").unwrap();
            }
        }
    }
    result
}
pub(super) fn sample(bytes: &[u8], size: u64) -> String {
    let mut sample = std::str::from_utf8(bytes);
    if let Err(err) = sample {
        if err.error_len().is_none() && size > bytes.len() as u64 {
            sample = std::str::from_utf8(&bytes[..err.valid_up_to()]);
        }
    }
    if let Ok(s) = sample {
        if !s
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\r' | '\n' | '\t'))
        {
            let mut out = String::new();
            for c in s.chars() {
                match c {
                    '\r' => (),
                    '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}' => out.push('\u{fffd}'),
                    _ => out.push(c),
                }
            }
            if out.starts_with("RGB\t") {
                out.insert(0, ' ');
            }
            if size > s.len() as u64 {
                out.push_str("\n…");
            }
            return out;
        }
    }
    let mut out = String::new();
    let n = bytes.len().min(4096);
    for (i, line) in bytes[..n].chunks(16).enumerate() {
        write!(out, "{:08x}  ", i * 16).unwrap();
        for c in line {
            write!(out, "{c:02x} ").unwrap();
        }
        for _ in line.len()..16 {
            out.push_str("   ");
        }
        out.push(' ');
        for &c in line {
            out.push(if c.is_ascii_graphic() { c as char } else { '.' });
        }
        out.push('\n');
    }
    if size > n as u64 {
        out.push('…');
    }
    out
}
pub(super) fn show(m: &Manager, src: &str, dst: &str) -> io::Result<String> {
    if !dst.is_empty() {
        return Err(error(BAD_INPUT));
    }
    let (mut f, stamp) = m.source_file(src)?;
    let mut bytes = vec![0; stamp.size.min(24 * 1024) as usize];
    f.read_exact(&mut bytes)?;
    let kind = formats::image(&bytes);
    let png = bytes.starts_with(b"\x89PNG\r\n\x1a\n");
    let result = if (png || kind.is_some()) && stamp.size <= 24 << 20 {
        let start = bytes.len();
        bytes.resize(stamp.size as usize, 0);
        f.read_exact(&mut bytes[start..])?;
        if let Some(kind) = kind {
            formats::decode(kind, &bytes)
                .or_else(|| formats::describe(&bytes[..start], stamp.size))
                .unwrap_or_else(|| format!("{kind} · E_IMG_DECODE"))
        } else {
            thumbnail(&bytes).unwrap_or_else(|_| "PNG · E_IMG_DECODE".into())
        }
    } else if png || kind.is_some() {
        format!("{} · E_IMG_SIZE · 24 MiB", kind.unwrap_or("PNG"))
    } else if bytes.starts_with(b"GIF8")
        || bytes.starts_with(b"BM")
        || bytes.get(4..8) == Some(b"ftyp")
            && matches!(
                bytes.get(8..12),
                Some(b"avif" | b"heic" | b"heix" | b"mif1")
            )
    {
        "E_IMG_CODEC · PNG / JPEG / WebP".into()
    } else {
        formats::describe(&bytes, stamp.size).unwrap_or_else(|| sample(&bytes, stamp.size))
    };
    stamp.verify(&f)?;
    Ok(result)
}

unsafe extern "C" {
    fn png_image_write_to_memory(
        p: *mut Png,
        dst: *mut u8,
        len: *mut usize,
        convert: i32,
        pixels: *const u8,
        stride: i32,
        map: *const u8,
    ) -> i32;
}
fn encode_screen(pixels: &[u32], width: usize, height: usize) -> io::Result<Vec<u8>> {
    if width == 0
        || height == 0
        || width > 4096
        || height > 4096
        || pixels.len() != width * height
        || pixels.len() > 8_388_608
    {
        return Err(error(22));
    }
    let mut image = Png {
        version: 1,
        width: width as u32,
        height: height as u32,
        format: 2,
        ..Default::default()
    };
    let mut rgb = Vec::with_capacity(pixels.len() * 3);
    for color in pixels {
        rgb.extend_from_slice(&color.to_be_bytes()[1..]);
    }
    let mut bytes = vec![0; 2 << 20];
    let mut n = bytes.len();
    if unsafe {
        png_image_write_to_memory(
            &mut image,
            bytes.as_mut_ptr(),
            &mut n,
            0,
            rgb.as_ptr(),
            0,
            std::ptr::null(),
        )
    } == 0
        || n > bytes.len()
    {
        return Err(error(27));
    }
    bytes.truncate(n);
    Ok(bytes)
}
fn store_screen(b: &mut Backend, bytes: &[u8]) -> io::Result<()> {
    use exchange_tools::Digest;
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| error(22))?
        .as_millis();
    let path = format!("home/Uke-Recovery-{stamp}.png");
    let mut digest = Digest::new()?;
    digest.update(bytes)?;
    let sha = digest.finish()?;
    let channel=if b.network_active { &mut b.network_files } else { &mut b.authorized };
    let socket = &mut channel.as_mut().ok_or_else(|| error(13))?.0;
    let mut call = |cmd: &str, expected: &str| -> io::Result<()> {
        let (code, msg) = exchange(socket, 15, &path, cmd)?;
        if code != 0 || msg != expected {
            return Err(error(5));
        }
        Ok(())
    };
    let n = bytes.len();
    let upload = (|| {
        call(&format!("start:{n}:{sha}"), &format!("ready:{n}"))?;
        let mut pos = 0;
        for data in bytes.chunks(240) {
            call(
                &format!("{pos}:{}", exchange_tools::hex(data)),
                &format!("wrote:{}", pos + data.len()),
            )?;
            pos += data.len();
        }
        call("finish", &format!("done:{sha}"))
    })();
    if upload.is_err() {
        let _ = call("abort", "aborted");
    }
    upload
}
#[no_mangle]
extern "C" fn recovery_capture(
    b: &mut Backend,
    pixels: *const u32,
    width: usize,
    height: usize,
) -> bool {
    if pixels.is_null()
        || width == 0
        || height == 0
        || width > 4096
        || height > 4096
        || width * height > 8_388_608
        || std::process::id() != 1
        || !b.touched
        || b.guest_active
        || b.file_usb
        || b.layout_frozen
        || !b.preferences_session()
        || crate::battery() < 40
        || crate::read("/sys/class/power_supply/qcom-battmgr-bat/health") != "Good"
    {
        return false;
    }
    let Ok(data) = encode_screen(
        unsafe { std::slice::from_raw_parts(pixels, width * height) },
        width,
        height,
    ) else {
        return false;
    };
    // The authenticated network worker owns the only mounted home. Keep
    // the existing bounded, no-overwrite file transaction in that namespace.
    if b.network_active { return store_screen(b,&data).is_ok(); }
    let rw = b.file_rw;
    if mode(b, true) != 0 {
        return false;
    }
    let ok = store_screen(b, &data).is_ok();
    (rw || mode(b, false) == 0) && ok
}
#[test]
fn screenshot_png_is_bounded_and_decodable() {
    let bytes = encode_screen(&[0x123456; 64], 8, 8).unwrap();
    assert!(thumbnail(&bytes).is_ok());
    assert!(encode_screen(&[0], 9999, 300).is_err());
}

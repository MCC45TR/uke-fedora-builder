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
    if w == 0 || h == 0 || w > 16384 || h > 16384 || w * h > 8_388_608 {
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
    Ok(result)
}
fn sample(bytes: &[u8], size: u64) -> String {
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
    let result = if bytes.starts_with(b"\x89PNG\r\n\x1a\n") && stamp.size <= 12 << 20 {
        let start = bytes.len();
        bytes.resize(stamp.size as usize, 0);
        f.read_exact(&mut bytes[start..])?;
        thumbnail(&bytes).unwrap_or_else(|_| sample(&bytes, stamp.size))
    } else {
        sample(&bytes, stamp.size)
    };
    stamp.verify(&f)?;
    Ok(result)
}

// SPDX-License-Identifier: MIT
//! Optional stock image codecs run only in the authenticated worker.
//! Other media formats are inspected without executing or following content.
use super::*;
use std::ffi::c_void;

type Handle = *mut c_void;
unsafe extern "C" {
    fn dlopen(path: *const c_char, flags: i32) -> Handle;
    fn dlclose(handle: Handle) -> i32;
    fn dlsym(handle: Handle, symbol: *const c_char) -> Handle;
}
struct Library(Handle);
impl Library {
    fn open(path: &CStr) -> Option<Self> {
        // Absolute paths in the trusted initramfs, never user input.
        let p = unsafe { dlopen(path.as_ptr(), 2) };
        if p.is_null() {
            None
        } else {
            Some(Self(p))
        }
    }
    fn symbol(&self, name: &CStr) -> Option<Handle> {
        let s = unsafe { dlsym(self.0, name.as_ptr()) };
        (!s.is_null()).then_some(s)
    }
}
impl Drop for Library {
    fn drop(&mut self) {
        unsafe {
            dlclose(self.0);
        }
    }
}
#[cfg(test)]
pub(super) fn available(path:&CStr)->bool {Library::open(path).is_some()}
fn pixels(w: i32, h: i32) -> Option<Vec<u8>> {
    if !(1..=16384).contains(&w) || !(1..=16384).contains(&h) || w * h > 8_388_608 {
        return None;
    }
    Some(vec![0; (w * h * 4) as usize])
}
fn webp(bytes: &[u8]) -> Option<String> {
    let lib = Library::open(c"/lib64/libwebp.so.7")?;
    type Info = unsafe extern "C" fn(*const u8, usize, *mut i32, *mut i32) -> i32;
    type Decode = unsafe extern "C" fn(*const u8, usize, *mut u8, usize, i32) -> *mut u8;
    let header = unsafe { std::mem::transmute::<Handle, Info>(lib.symbol(c"WebPGetInfo")?) };
    let decode =
        unsafe { std::mem::transmute::<Handle, Decode>(lib.symbol(c"WebPDecodeRGBAInto")?) };
    let (mut w, mut h) = (0, 0);
    if unsafe { header(bytes.as_ptr(), bytes.len(), &mut w, &mut h) } != 1 {
        return None;
    }
    let mut rgba = pixels(w, h)?;
    if unsafe {
        decode(
            bytes.as_ptr(),
            bytes.len(),
            rgba.as_mut_ptr(),
            rgba.len(),
            4 * w,
        )
    }
    .is_null()
    {
        return None;
    }
    Some(preview::rgba(w as usize, h as usize, &rgba))
}
fn jpeg(bytes: &[u8]) -> Option<String> {
    let lib = Library::open(c"/lib64/libturbojpeg.so.0")?;
    type Init = unsafe extern "C" fn() -> Handle;
    type Destroy = unsafe extern "C" fn(Handle) -> i32;
    type Header = unsafe extern "C" fn(
        Handle,
        *const u8,
        usize,
        *mut i32,
        *mut i32,
        *mut i32,
        *mut i32,
    ) -> i32;
    type Decode =
        unsafe extern "C" fn(Handle, *const u8, usize, *mut u8, i32, i32, i32, i32, i32) -> i32;
    let init = unsafe { std::mem::transmute::<Handle, Init>(lib.symbol(c"tjInitDecompress")?) };
    let destroy = unsafe { std::mem::transmute::<Handle, Destroy>(lib.symbol(c"tjDestroy")?) };
    let header =
        unsafe { std::mem::transmute::<Handle, Header>(lib.symbol(c"tjDecompressHeader3")?) };
    let decode = unsafe { std::mem::transmute::<Handle, Decode>(lib.symbol(c"tjDecompress2")?) };
    let handle = unsafe { init() };
    if handle.is_null() {
        return None;
    }
    let result = (|| {
        let (mut w, mut h, mut sub, mut space) = (0, 0, 0, 0);
        if unsafe {
            header(
                handle,
                bytes.as_ptr(),
                bytes.len(),
                &mut w,
                &mut h,
                &mut sub,
                &mut space,
            )
        } != 0
        {
            return None;
        }
        if !(1..=16384).contains(&w) || !(1..=16384).contains(&h) || w*h > 64_000_000 {
            return None;
        }
        // libjpeg-turbo performs the inverse DCT at reduced resolution.
        let scale = [8,4,2,1].into_iter().find(|&d|w.max(h)>=192*d).unwrap_or(1);
        let (w,h) = ((w+scale-1)/scale,(h+scale-1)/scale);
        let mut rgba = pixels(w, h)?;
        // TJPF_RGBA with TJFLAG_STOPONWARNING and TJFLAG_LIMITSCANS.
        if unsafe {
            decode(
                handle,
                bytes.as_ptr(),
                bytes.len(),
                rgba.as_mut_ptr(),
                w,
                w * 4,
                h,
                7,
                8192 | 32768,
            )
        } != 0
        {
            return None;
        }
        Some(preview::rgba(w as usize, h as usize, &rgba))
    })();
    unsafe {
        destroy(handle);
    }
    result
}
pub(super) fn image(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"\xff\xd8\xff") {
        return Some("JPEG");
    }
    if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP") {
        return Some("WebP");
    }
    None
}
pub(super) fn decode(kind: &str, b: &[u8]) -> Option<String> {
    if kind == "JPEG" {
        jpeg(b)
    } else {
        webp(b)
    }
}
fn jpeg_size(mut b: &[u8]) -> Option<(u16, u16)> {
    b = b.get(2..)?;
    while b.starts_with(&[0xff]) {
        let marker = *b.get(1)?;
        let n = u16::from_be_bytes(b.get(2..4)?.try_into().ok()?) as usize;
        if n < 2 || matches!(marker, 0xda | 0xd9) {
            return None;
        }
        if matches!(marker, 0xc0..=0xc3) && n >= 8 {
            return Some((
                u16::from_be_bytes(b.get(7..9)?.try_into().ok()?),
                u16::from_be_bytes(b.get(5..7)?.try_into().ok()?),
            ));
        }
        b = b.get(2 + n..)?;
    }
    None
}
fn after<'a>(b: &'a [u8], key: &[u8]) -> Option<&'a [u8]> {
    let pos = b.windows(key.len()).position(|s| s == key)?;
    b.get(pos + key.len()..)
}
fn printable(b: &[u8]) -> String {
    b.iter()
        .take(180)
        .map(|&c| if c.is_ascii_graphic() { c as char } else { ' ' })
        .collect()
}
fn wave(b: &[u8]) -> Option<String> {
    if !b.starts_with(b"RIFF") || b.get(8..12)? != b"WAVE" {
        return None;
    }
    let mut chunks = b.get(12..)?;
    let mut fmt = None;
    while chunks.len() >= 8 {
        let size = u32::from_le_bytes(chunks[4..8].try_into().ok()?) as usize;
        let bytes = &chunks[8..];
        if &chunks[..4] == b"fmt " && size >= 16 {
            let a = bytes.get(..16)?;
            let u = |i: usize| u16::from_le_bytes([a[i], a[i + 1]]);
            let rate = u32::from_le_bytes(a[4..8].try_into().ok()?);
            fmt = Some((u(0), u(2), rate, u(14)));
        }
        if &chunks[..4] == b"data" {
            let (codec, ch, rate, bits) = fmt?;
            let mut s = format!("WAVE  ·  {rate} Hz  ·  {ch} ch  ·  {bits} bit\n");
            if codec == 1 && bits == 16 && ch != 0 && rate != 0 {
                let n = size.min(bytes.len());
                let samples = &bytes[..n];
                s.push_str(&format!(
                    "{:.2} s\n",
                    size as f64 / (2. * ch as f64 * rate as f64)
                ));
                // A compact peak envelope for the bounded prefix, not playback.
                if n >= 96 {
                    let peaks: Vec<_> = samples
                        .chunks((n / 96) * 2)
                        .take(48)
                        .map(|part| {
                            part.chunks_exact(2)
                                .map(|p| i16::from_le_bytes([p[0], p[1]]).unsigned_abs())
                                .max()
                                .unwrap_or(0)
                        })
                        .collect();
                    s.push_str(&format!("PCM  ·  first {} B\n", n / 96 * 96));
                    for level in (0..8).rev() {
                        for &peak in &peaks {
                            s.push(if peak > level * 4096 { '|' } else { ' ' });
                        }
                        s.push('\n');
                    }
                }
            }
            return Some(s);
        }
        chunks = bytes.get(size + (size % 2)..)?;
    }
    None
}
pub(super) fn describe(b: &[u8], size: u64) -> Option<String> {
    if let Some(kind) = image(b) {
        let dimensions = if kind == "JPEG" { jpeg_size(b) } else { None };
        let d = dimensions
            .map(|(w, h)| format!("  ·  {w} × {h}"))
            .unwrap_or_default();
        return Some(format!(
            "{kind}{d}  ·  {size} B\n{}",
            preview::sample(&b[..b.len().min(4096)], size)
        ));
    }
    if let Some(w) = wave(b) {
        return Some(w);
    }
    if b.starts_with(b"%PDF-") {
        let mut text = printable(b.get(..8)?);
        text.push_str(&format!("   ·   {size} B\n"));
        for field in ["Title", "Author", "Creator", "Subject"] {
            if let Some(value) = after(b, format!("/{field} (").as_bytes()) {
                if let Some(end) = value.iter().position(|&c| c == b')') {
                    text.push_str(&format!("{field}   {}\n", printable(&value[..end])));
                }
            }
        }
        for line in b.split(|&c| c == b'\n').take(512) {
            if let Some(start) = after(line, b"(") {
                if let Some(end) = start.windows(4).position(|v| v == b") Tj") {
                    text.push_str(&printable(&start[..end]));
                    text.push('\n');
                }
            }
        }
        return Some(text);
    }
    if b.get(4..8) == Some(b"ftyp") {
        let mut text = format!(
            "ISO BMFF   ·   {}   ·   {size} B\n",
            printable(b.get(8..12)?)
        );
        if let Some(head) = after(b, b"mvhd").filter(|h| h.len() >= 20 && h[0] == 0) {
            let rate = u32::from_be_bytes(head[12..16].try_into().ok()?);
            let duration = u32::from_be_bytes(head[16..20].try_into().ok()?);
            if rate != 0 && duration != u32::MAX {
                text.push_str(&format!("{:.2} s\n", duration as f64 / rate as f64));
            }
        }
        for kind in ["avc1", "hvc1", "hev1", "av01", "mp4a", "Opus", "vp09"] {
            if after(b, kind.as_bytes()).is_some() {
                text.push_str(&format!("{kind}\n"))
            }
        }
        return Some(text);
    }
    if b.starts_with(b"ID3") || b.starts_with(b"fLaC") || b.starts_with(b"OggS") {
        return Some(format!(
            "{}   ·   {size} B\n{}",
            printable(b.get(..4)?),
            preview::sample(b, size)
        ));
    }
    if after(&b[..b.len().min(1024)], b"<svg").is_some() {
        let text = std::str::from_utf8(b).ok()?;
        if text.trim_start().starts_with('<') {
            return Some(format!(
                "SVG   ·   XML   ·   {size} B\n{}",
                preview::sample(b, size).replace("><", ">\n<")
            ));
        }
    }
    None
}

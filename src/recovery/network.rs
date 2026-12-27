// SPDX-License-Identifier: MIT
use crate::{images, maintenance, remote, wifi};
use std::{
    io::{self, Read, Write},
    os::unix::net::UnixStream,
    time::Duration,
};

struct Input([u8; 512]);
impl Drop for Input {
    fn drop(&mut self) {
        for v in &mut self.0 {
            unsafe { std::ptr::write_volatile(v, 0) }
        }
    }
}
fn invalid() -> io::Error {
    io::ErrorKind::InvalidInput.into()
}
fn reply(s: &mut UnixStream, kind: u8, value: &str) -> io::Result<()> {
    let [lo, hi] = u16::try_from(value.len())
        .map_err(|_| invalid())?
        .to_le_bytes();
    s.write_all(&[kind, lo, hi])?;
    s.write_all(value.as_bytes())
}
fn decode(op: u8, b: &[u8]) -> io::Result<&str> {
    let v = std::str::from_utf8(b).map_err(|_| invalid())?;
    if v.chars().any(char::is_control) {
        return Err(invalid());
    }
    match op {
        3 if v.len() >= 18
            && matches!(b[0], b'0' | b'1')
            && v.get(1..18).is_some_and(|s| {
                s.split(':').count() == 6
                    && s.split(':')
                        .all(|p| p.len() == 2 && p.bytes().all(|n| n.is_ascii_hexdigit()))
            }) =>
        {
            Ok(v)
        }
        72 if v.starts_with("OS") && v.len() <= 32 &&
            v.bytes().all(|c|c.is_ascii_uppercase()||c.is_ascii_digit()||c==b'.') => Ok(v),
        5 if !v.is_empty() && v.len() <= 20 && v.bytes().all(|c| c.is_ascii_digit()) => Ok(v),
        17 | 18 if remote::pairing::fingerprint(v).is_some()=>Ok(v),
        20..=39 if b.len() <= 480 => Ok(v),
        40..=59 | 65..=69 if b.len() <= 512 => Ok(v),
        1 | 2 | 4 | 6..=16 | 19 | 70 | 71 | 109 | 80..=108 if v.is_empty() => Ok(v),
        _ => Err(invalid()),
    }
}
pub fn serve(mut socket: UnixStream, user: &str) -> io::Result<()> {
    socket.set_read_timeout(Some(Duration::from_secs(960)))?;
    socket.set_write_timeout(Some(Duration::from_secs(5)))?;
    socket.write_all(&[0])?;
    let mut ssh: Option<remote::Remote> = None;
    let mut initial = true;
    loop {
        let mut header = [0u8; 3];
        if socket.read(&mut header[..1])? == 0 {
            return Ok(());
        }
        socket.read_exact(&mut header[1..])?;
        let [op, lo, hi] = header;
        let mut input = Input([0; 512]);
        let b = input
            .0
            .get_mut(..u16::from_le_bytes([lo, hi]) as usize)
            .ok_or_else(invalid)?;
        socket.read_exact(b)?;
        let guest=user.is_empty();
        if guest && !matches!(op,1..=3|6..=8|17|19|70|71) {
            reply(&mut socket,1,"denied")?;
            continue
        }
        let arg=if guest && op==19 {
            std::str::from_utf8(b).map_err(|_|invalid())?
        }else{decode(op,b)?};
        let value = (|| -> io::Result<String> {
            match op {
                1 => wifi::scan(false),
                2 if initial => { initial=false; wifi::first_scan() }
                2 => wifi::scan(true),
                3 => {
                    ssh = None;
                    wifi::connect(&arg[1..18], &arg[18..], !guest && arg.starts_with('1'))?;
                    wifi::scan(false)
                }
                4 => images::catalog(),
                5 => images::download(arg, |done, total| {
                    reply(&mut socket, 2, &format!("{done} {total}"))
                }),
                6 | 8 | 19 => {
                    if op != 8 {
                        // A policy change terminates children of the old listener first.
                        drop(ssh.take());
                        ssh = Some(remote::start(user, &wifi::address()?, op==19,arg)?);
                    }
                    let result = ssh.as_mut().ok_or_else(invalid)?.info();
                    if result.is_err() {
                        ssh = None
                    }
                    result
                }
                7 => {
                    ssh = None;
                    Ok(String::new())
                }
                9 => maintenance::logs(),
                10..=12 => {
                    if op!=10 {ssh = None;}
                    maintenance::launch(op)
                }
                13 | 14 => crate::care::request(op),
                15 | 16 => {
                    ssh = None;
                    crate::care::request(op)
                }
                17 | 18 => {ssh=None;remote::pairing::install(if guest{"recovery"}else{user},arg,op==18)}
                24=>crate::online::check(arg,|s|reply(&mut socket,2,s)),
                20..=39 => {
                    ssh = None;
                    images::request(op, arg)
                }
                40..=59 => {
                    if !matches!(op,40..=46|50|53..=59){ssh = None;}
                    crate::vault::request(op, arg, user)
                }
                80..=108 => {
                    if matches!(op,92..=95|108) { ssh = None; }
                    crate::rescue::worker(op)
                }
                72 => {
                    maintenance::resources()?;
                    unsafe extern "C" { fn oem_import(release:*const u8, len:usize)->i32; }
                    match unsafe { oem_import(arg.as_ptr(),arg.len()) } {
                        0 => Ok(format!("{arg} 22/22 staged only. No firmware partition written.")),
                        2 => Err(invalid()),
                        _ => Err(io::Error::other("import failed")),
                    }
                }
                65 => wifi::advanced(op, arg),
                109 => {ssh=None; initial=true; wifi::networking(false)?; wifi::networking(true)}
                70 | 71 => {
                    ssh = None;
                    initial = true;
                    wifi::networking(op == 70)
                }
                66..=69 => {
                    ssh = None;
                    wifi::advanced(op, arg)
                }
                _ => Err(invalid()),
            }
        })();
        drop(input);
        match value {
            Ok(v) => reply(&mut socket, 0, &v)?,
            Err(e) => reply(
                &mut socket,
                1,
                match e.kind() {
                    io::ErrorKind::NotFound if op==6 => "no-key",
                    io::ErrorKind::NotFound if op==2 => "no-radio",
                    io::ErrorKind::Unsupported if op==2 => "unmanaged",
                    io::ErrorKind::WouldBlock if op==2 => "not-ready",
                    io::ErrorKind::StorageFull => "space",
                    io::ErrorKind::NotConnected => "offline",
                    io::ErrorKind::AlreadyExists => "exists",
                    io::ErrorKind::PermissionDenied => "denied",
                    _ => "failed",
                },
            )?,
        }
    }
}
pub fn report(option: &str) -> io::Result<()> {
    unsafe extern "C" {
        fn geteuid() -> u32;
    }
    if unsafe { geteuid() } != 0 {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    if option == "--image-status" {
        let rows = images::catalog()?;
        println!("assets={}", rows.lines().count());
        return Ok(());
    }
    let rows = wifi::scan(option == "--network-scan")?;
    let addr = wifi::address().ok();
    let saved = rows.lines().filter(|r| r.ends_with("\t1")).count();
    let mut bands = [0; 3];
    for row in rows.lines() {
        if let Some(freq) = row.split('\t').nth(2).and_then(|s| s.parse::<u32>().ok()) {
            bands[match freq {
                2400..=2500 => 0,
                4900..=5900 => 1,
                _ => 2,
            }] += 1;
        }
    }
    println!(
        "wifi_24={} wifi_5={} other={} ipv4={} saved={saved}",
        bands[0],
        bands[1],
        bands[2],
        addr.is_some()
    );
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fixed_protocol() {
        assert!(decode(3, b"1AB:cd:ef:09:18:ff secret ").is_ok());
        assert!(decode(5, b"42").is_ok());
        assert!(decode(72,b"OS3.0.304.0.WOZMIXM").is_ok());
        assert!(decode(72,b"OS/../bad").is_err());
        assert!(decode(72,b"").is_err());
        for op in [19, 70, 71] {
            assert!(decode(op, b"").is_ok());
            assert!(decode(op, b"argument").is_err());
        }
        for op in 80..=108 {
            assert_eq!(decode(op, b"").unwrap(), "");
            assert!(decode(op, b"argument").is_err());
        }
        assert!(decode(109, b"").is_ok()); assert!(decode(110, b"").is_err());
        assert!(decode(20, b"").is_ok() && decode(40, b"").is_ok());
        assert!(decode(20, &[b'1'; 481]).is_err());
        for (op, v) in [
            (3, "1invalid"),
            (3, "1AB:cd:ef:09:18:ffsecret\n"),
            (3, "0AB:cd:ef:09:18:ü"),
            (5, "-1"),
            (5, "http://test"),
            (11, "--no-gpgchecks"),
            (19, "password"),
            (20, "a\nb"),
            (65, "bad\tkey"),
        ] {
            assert!(decode(op, v.as_bytes()).is_err());
        }
    }
    #[test]
    fn partial_frame_and_drop() {
        let (mut a, b) = UnixStream::pair().unwrap();
        let t = std::thread::spawn(|| serve(b, "demo"));
        let mut r = [9];
        a.read_exact(&mut r).unwrap();
        assert_eq!(r, [0]);
        a.write_all(&[7]).unwrap();
        a.write_all(&[0, 0]).unwrap();
        let mut f = [1; 3];
        a.read_exact(&mut f).unwrap();
        assert_eq!(f, [0; 3]);
        drop(a);
        t.join().unwrap().unwrap();
    }
}

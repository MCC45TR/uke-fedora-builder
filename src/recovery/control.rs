// SPDX-License-Identifier: MIT
//! Local command channel. Only a live, locally authorized session can own it.
//! The server never executes text. UI dispatches one bounded request at a time.
use crate::Backend;
use std::{
    io::{self, Read, Write},
    os::{
        fd::AsRawFd,
        linux::net::SocketAddrExt,
        unix::net::{SocketAddr, UnixListener, UnixStream},
    },
    time::Duration,
};
pub const HELP:&str = "ukerec status | ps | jobs | result | version
ukerec reboot [check] [system|linux|android|A|B|recovery|fastboot|bootloader|rescue|poweroff]
Serial only. Use reboot targets and reboot check TARGET before switching.
ukerec usb speed (UDC state, current and maximum link speeds)
ukerec wifi on | off | scan | list | status | connect INDEX [PSK] | save INDEX PSK
ukerec ssh status | password [guest-passphrase] | keys | off
ukerec display status | rotate auto|0|90|180|270 | scale 1.5|1.75|2|2.25|2.5|2.75|3
ukerec display brightness 5..100|auto | display timeout 0|15|30|60|120|300 (seconds)
ukerec display hz [60|90|120|144] (native panel modes only)
ukerec services stop | files on | files free [home|usb] | files chmod home/path MODE
ukerec wifi profiles | hidden SSID PSK | hidden-save SSID PSK
ukerec wifi dhcp UUID CONFIRM | static UUID IP/PREFIX GATEWAY DNS CONFIRM | forget UUID CONFIRM
ukerec cpu status|auto|save | files ls [home/path] | files mkdir home/path
ukerec files cp|mv home/source home/destination | files status|cancel
ukerec firmware list|verify|audit|status | firmware stage RELEASE CONFIRM (offline import only)
ukerec backup status|list|snapshots | backup usb|full|incremental PASSPHRASE | backup remote USER@HOST PASSPHRASE
ukerec update status|check|apply CONFIRM|repair CONFIRM | images list|download ID
ukerec install check stable|dev plasma|gnome|mobile bash|fish|zsh (read-only)
ukerec diag [wifi|power|cpu|usb|log|rotation|network|memory|mounts|thermal|storage|services]
ukerec backup snapshot CONFIRM | backup clone ID CONFIRM | check packages|system
ukerec log | ukerec mfetch | ukerec power | ukerec rotation | ukerec thermal
Start offline with files on or use wifi on. wifi off keeps files active.
Use result after queued work. services stop closes Wi-Fi, SSH and files.
ukerec linux list | linux TOOL [ARGS] (installed Fedora SSH tools, user privileges)
ukerec network dns-test HOST | speedtest HTTPS_URL (Fedora SSH)
ukerec network reset CONFIRM (serial only, close SSH) | wifi reconnect INDEX
Via SSH use --stdin instead of a secret (read one line from stdin).";
fn invalid() -> io::Error {
    io::ErrorKind::InvalidInput.into()
}
fn address() -> io::Result<SocketAddr> {
    SocketAddr::from_abstract_name(b"uke.recovery.control.v1")
}
fn credentials(s: &UnixStream) -> io::Result<[u32; 3]> {
    unsafe extern "C" {
        fn getsockopt(fd: i32, level: i32, opt: i32, buf: *mut u32, len: *mut u32) -> i32;
    }
    let mut creds = [0; 3];
    let mut len = 12;
    if unsafe { getsockopt(s.as_raw_fd(), 1, 17, creds.as_mut_ptr(), &mut len) } != 0 || len != 12 {
        return Err(invalid());
    }
    Ok(creds)
}
fn peer(s: &UnixStream) -> io::Result<u32> {
    Ok(credentials(s)?[1])
}
fn valid(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 512
        && s.split('\t').count() <= 8
        && s.chars().all(|c| !c.is_control() || c == '\t')
}
#[derive(Default)]
pub struct Port {
    pub(crate) tools: crate::toolbox::State,
    socket: Option<UnixListener>,
    client: Option<UnixStream>,
}
pub fn fd(b: &mut Backend) -> i32 {
    if std::process::id() != 1 || (b.serial.is_none() && !b.network_active) {
        b.control = Port::default();
        return -1;
    }
    if b.control.socket.is_none() {
        let Ok(listener) = address().and_then(|a| UnixListener::bind_addr(&a)) else {
            return -1;
        };
        if listener.set_nonblocking(true).is_err() {
            return -1;
        }
        b.control.socket = Some(listener);
    }
    b.control.socket.as_ref().map_or(-1, AsRawFd::as_raw_fd)
}
pub fn receive(b: &mut Backend) -> io::Result<String> {
    let (mut stream, _) = b.control.socket.as_ref().ok_or_else(invalid)?.accept()?;
    let uid = peer(&stream)?;
    let owner = b
        .network_owner
        .map(|p| p.0)
        .or_else(|| crate::usb::owner(b));
    if uid < 1000 || owner != Some(uid) || b.layout_frozen || b.detached.is_some() {
        return Err(invalid());
    }
    stream.set_read_timeout(Some(Duration::from_millis(60)))?;
    stream.set_write_timeout(Some(Duration::from_millis(60)))?;
    let mut raw = String::new();
    (&mut stream).take(513).read_to_string(&mut raw)?;
    if !valid(&raw) {
        return Err(invalid());
    }
    if (raw.split('\t').next() == Some("reboot") || raw.starts_with("boot\trollback"))
        && !crate::usb::serial_peer(b, credentials(&stream)?[0])
    {
        stream.write_all(b"error: reboot requires the locally authorized serial console")?;
        return Err(invalid());
    }
    b.control.client = Some(stream);
    Ok(raw)
}
pub fn respond(b: &mut Backend, text: &str) -> io::Result<String> {
    let mut stream = b.control.client.take().ok_or_else(invalid)?;
    let msg = if text.len() > 32768 {
        "error: response too long"
    } else {
        text
    };
    stream.write_all(msg.as_bytes())?;
    Ok("ok".into())
}
pub fn request(a: &[&str]) -> io::Result<String> {
    if a.is_empty() || matches!(a, ["help" | "-h" | "--help"]) {
        return Ok([
            HELP,
            crate::toolbox::HELP,
            crate::partition::HELP,
            crate::rescue::HELP,
        ]
        .join("\n"));
    }
    if let ["help", group] = a {
        let full = request(&["help"])?;
        let items = full
            .lines()
            .filter(|l| {
                l.split(|c: char| !c.is_ascii_alphanumeric())
                    .any(|w| w == *group)
            })
            .collect::<Vec<_>>();
        return if *group == "partition" {
            Ok(crate::partition::HELP.into())
        } else if items.is_empty() {
            Err(invalid())
        } else {
            Ok(items.join("\n"))
        };
    }
    let mut output = String::new();
    if crate::client::foreground(a, request, |s| {
        if output.len() + s.len() + 1 > 32768 {
            return Err(io::Error::other("output limit; use fewer samples"));
        }
        if !output.is_empty() {
            output.push('\n')
        }
        output.push_str(s);
        Ok(())
    })? {
        return Ok(output);
    }
    if a == ["version"] || a == ["--version"] {
        return Ok(crate::VERSION.into());
    }
    if a.iter().any(|s| s.chars().any(char::is_control)) {
        return Err(invalid());
    }
    let raw = a.join("\t");
    if !valid(&raw) {
        return Err(invalid());
    }
    let mut stream = UnixStream::connect_addr(&address()?)?;
    if peer(&stream)? != 0 {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    stream.set_read_timeout(Some(Duration::from_secs(12)))?;
    stream.write_all(raw.as_bytes())?;
    stream.shutdown(std::net::Shutdown::Write)?;
    let mut msg = String::new();
    stream.take(32769).read_to_string(&mut msg)?;
    if msg.is_empty() || msg.len() > 32768 {
        return Err(io::ErrorKind::UnexpectedEof.into());
    }
    if msg.starts_with("error:") {
        return Err(io::Error::other(msg));
    }
    Ok(msg)
}
#[path="linux_user.rs"]
mod linux_user;
pub fn cli(mut a: Vec<String>) -> io::Result<()> {
    let args = a.iter().map(String::as_str).collect::<Vec<_>>();
    if matches!(args.as_slice(),["linux",..]|["network","speedtest"|"dns-test",..]) {
        return linux_user::run(&args);
    }
    if crate::client::secret(&args) && args.last() != Some(&"--stdin") {
        return Err(io::Error::other("provide the secret via --stdin"));
    }
    if crate::client::foreground(&args, request, |s| writeln!(io::stdout().lock(), "{s}"))? {
        return Ok(());
    }
    if a.last().is_some_and(|v| v == "--stdin") {
        let mut line = String::new();
        use std::io::BufRead;
        io::stdin().lock().take(514).read_line(&mut line)?;
        if line.ends_with('\n') {
            line.pop();
        }
        if line.is_empty() || line.len() > 512 {
            return Err(invalid());
        }
        *a.last_mut().unwrap() = line;
    }
    let msg = request(&a.iter().map(String::as_str).collect::<Vec<_>>())?;
    match writeln!(io::stdout().lock(), "{msg}") {
        Err(e) if e.kind() == io::ErrorKind::BrokenPipe => Ok(()),
        result => result,
    }
}
#[test]
fn control_frames_and_identity() {
    assert!(valid("wifi\tlist"));
    for text in [
        "",
        "wifi\nreboot",
        "ps\0",
        "a\tb\tc\td\te\tf\tg\th\ti",
        &"a".repeat(513),
    ] {
        assert!(!valid(text));
    }
    let (a, _) = UnixStream::pair().unwrap();
    unsafe extern "C" {
        fn getuid() -> u32;
    }
    assert_eq!(peer(&a).unwrap(), unsafe { getuid() });
    assert!(request(&["help"]).unwrap().contains("backup"));
    assert!(request(&["wifi\toff"]).is_err());
    for group in [
        "boot",
        "partition",
        "repair",
        "test",
        "luks",
        "backup",
        "rpm",
        "watch",
        "kernel",
        "jobs",
        "disk",
        "report",
    ] {
        assert!(!request(&["help", group]).unwrap().is_empty());
    }
    assert_eq!(fd(&mut Backend::default()), -1);
}

#[test]
#[ignore = "private PID, user and network namespaces only"]
fn authorized_control_socket() {
    assert_eq!(std::process::id(), 1);
    let mut b = Backend {
        network_active: true,
        network_owner: Some((1000, 1000)),
        ..Default::default()
    };
    assert!(fd(&mut b) >= 0);
    unsafe extern "C" {
        fn fork() -> i32;
        fn setuid(uid: u32) -> i32;
        fn waitpid(pid: i32, status: *mut i32, flags: i32) -> i32;
        fn _exit(code: i32) -> !;
    }
    for (uid, reboot) in [(1001, false), (1000, false), (1000, true)] {
        let pid = unsafe { fork() };
        if pid == 0 {
            if unsafe { setuid(uid) } != 0 {
                unsafe { _exit(2) }
            }
            let result = request(if reboot {
                &["reboot", "linux"]
            } else {
                &["wifi", "list"]
            });
            let ok = if uid == 1000 && !reboot {
                result.as_deref().ok() == Some("connected")
            } else {
                result.is_err()
            };
            unsafe { _exit(i32::from(!ok)) }
        }
        assert!(pid > 0);
        let mut accepted = false;
        for _ in 0..100 {
            match receive(&mut b) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(10))
                }
                Err(e) => {
                    assert!(uid == 1001 || reboot);
                    assert_eq!(e.kind(), io::ErrorKind::InvalidInput);
                    accepted = true;
                    break;
                }
                Ok(s) => {
                    assert_eq!(uid, 1000);
                    assert_eq!(s, "wifi\tlist");
                    respond(&mut b, "connected").unwrap();
                    accepted = true;
                    break;
                }
            }
        }
        assert!(accepted);
        let mut exit = 0;
        assert_eq!(unsafe { waitpid(pid, &mut exit, 0) }, pid);
        assert_eq!(exit, 0);
    }
    b.network_active = false;
    assert_eq!(fd(&mut b), -1);
}

// SPDX-License-Identifier: MIT
// Linux PC companion for the locally authorized Uke Recovery ACM console.
// Build with rustc --edition=2021 -O ukerec.rs
#[allow(dead_code)]
mod client;
mod pc_lan;
mod pc_transfer;
use std::{
    fs::{self, File, OpenOptions},
    io::{self, IsTerminal, Read, Write},
    os::unix::fs::FileTypeExt,
    path::PathBuf,
    process::{Command, Stdio},
    time::{Duration, Instant},
};
fn err(msg: &str) -> io::Error {
    io::Error::other(msg)
}
fn device() -> io::Result<PathBuf> {
    let mut found = Vec::new();
    for ent in fs::read_dir("/sys/class/tty")? {
        let e = ent?;
        if !e.file_name().as_encoded_bytes().starts_with(b"ttyACM") {
            continue;
        }
        let Ok(dev) = e.path().join("device").canonicalize() else {
            continue;
        };
        let Some(p) = dev.ancestors().find(|p| p.join("idVendor").exists()) else {
            continue;
        };
        let keys = [
            ("idVendor", "1d6b"),
            ("idProduct", "0104"),
            ("serial", "UkeRecovery"),
            ("manufacturer", "Xiaomi"),
        ];
        if keys
            .iter()
            .all(|(f, s)| fs::read_to_string(p.join(f)).unwrap_or_default().trim() == *s)
        {
            let tty = PathBuf::from("/dev").join(e.file_name());
            if tty.symlink_metadata()?.file_type().is_char_device() {
                found.push(tty);
            }
        }
    }
    if found.len() != 1 {
        return Err(err("Tek bir Uke Recovery seri aygıtı bekleniyor. USB kablosunu ve tabletteki seri kabuk iznini kontrol edin."));
    }
    Ok(found.remove(0))
}
fn frame(args: &[String]) -> io::Result<String> {
    let mut command = String::from("ukerec");
    for s in args {
        if s.chars().any(char::is_control) {
            return Err(err("Denetim karakteri geçersiz."));
        }
        command.push_str(" '");
        command.push_str(&s.replace('\'', "'\\''"));
        command.push('\'');
    }
    if command.len() > 512 {
        return Err(err("Seri komut 512 baytı aşıyor."));
    }
    Ok(command)
}
fn read_reply(f: &mut File) -> io::Result<String> {
    let start = Instant::now();
    let mut buf = Vec::new();
    while start.elapsed() < Duration::from_secs(18) && buf.len() < 150000 {
        let mut b = [0; 4096];
        let n = f.read(&mut b)?;
        if n == 0 {
            std::thread::sleep(Duration::from_millis(10));
            continue;
        }
        buf.extend_from_slice(&b[..n]);
        if buf.ends_with(b"\r\n$ ") {
            buf.truncate(buf.len() - 4);
            return Ok(String::from_utf8_lossy(&buf)
                .chars()
                .filter(|c| !c.is_control() || matches!(c, '\n' | '\t'))
                .collect());
        }
    }
    Err(err(
        "Yanıt eksik. Komutu yeniden göndermeden önce işleri kontrol edin.",
    ))
}
fn run() -> io::Result<()> {
    let mut args: Vec<_> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|s| s == "lan") {
        return pc_lan::run(&args[1..]);
    }
    if args.is_empty() || args == ["--help"] {
        println!("Uke Recovery PC • USB ACM + LAN\nukerec lan help\nukerec help | doctor | boot verify | wait tools | status --json | partition list | help partition\nukerec report export RAPOR.tar | files pull home/yol YEREL | files push YEREL home/yol\nParolaları komut satırına yazmayın. Son argüman olarak --stdin ile borudan bir satır verin.\nÖnce tablette Seri kabuk izni verin ve diğer seri terminalleri kapatın.");
        return Ok(());
    }
    let secret = args.last().is_some_and(|v| v == "--stdin");
    let sub = |g: &str, s: &str| args.len() > 1 && args[0] == g && args[1] == s;
    let needs = client::secret(&args.iter().map(String::as_str).collect::<Vec<_>>())
        || (sub("wifi", "connect")
            || sub("wifi", "save")
            || sub("wifi", "hidden")
            || sub("wifi", "hidden-save"))
            && args.len() > 3
        || sub("ssh", "password") && args.len() > 2
        || (sub("backup", "usb")
            || sub("backup", "full")
            || sub("backup", "incremental")
            || sub("backup", "remote"))
            && args.len() > 2;
    if needs && !secret {
        return Err(err("Parolayı --stdin ile girin."));
    }
    if secret {
        if !needs || io::stdin().is_terminal() {
            return Err(err("--stdin için parolayı boru üzerinden gönderin."));
        }
        let mut line = String::new();
        use std::io::BufRead;
        io::stdin().lock().take(514).read_line(&mut line)?;
        if line.ends_with('\n') {
            line.pop();
        }
        if line.is_empty() {
            return Err(err("Boş parola."));
        }
        *args.last_mut().unwrap() = line;
    }

    let path = device()?;
    let mut tty = OpenOptions::new().read(true).write(true).open(&path)?;
    tty.try_lock().map_err(|_| err("Seri aygıt kullanımda."))?;
    if device()? != path {
        return Err(err("Seri aygıt değişti."));
    }
    if !Command::new("/usr/bin/stty")
        .args([
            "115200", "cs8", "-cstopb", "-parenb", "-crtscts", "clocal", "raw", "-echo", "min",
            "0", "time", "2",
        ])
        .stdin(Stdio::from(tty.try_clone()?))
        .status()?
        .success()
    {
        return Err(err("Seri aygıt ayarlanamadı."));
    }
    let mut buf = [0; 4096];
    for i in 0..40 {
        if tty.read(&mut buf)? == 0 {
            break;
        }
        if i == 39 {
            return Err(err("Seri kabuk meşgul."));
        }
    }
    tty.write_all(b"ukerec version\r")?;
    if !matches!(
        read_reply(&mut tty)?.as_str(),
        "3.2.1"
            | "3.3.0"
            | "3.4.0"
            | "3.5.0"
            | "3.6.0"
            | "3.7.0"
            | "3.7.1"
            | "3.8.0"
            | "3.9.0"
            | "3.10.0"
            | "3.10.1"
            | "3.11.0"
            | "3.12.0"
            | "3.13.0"
            | "3.14.0"
            | "3.15.0"
            | "3.15.1"
            | "3.15.2"
            | "3.16.0"
            | "3.17.0"
            | "3.18.0"
            | "3.19.0"
            | "3.20.0"
            | "3.21.0"
            | "3.22.0"
            | "3.22.1"
            | "3.22.2"
    ) {
        return Err(err(
            "Recovery 3.2.1, 3.3.0, 3.4.0, 3.5.0, 3.6.0, 3.7.0, 3.7.1, 3.8.0, 3.9.0, 3.10.0, 3.10.1, 3.11.0, 3.12.0, 3.13.0, 3.14.0, 3.15.0, 3.15.1, 3.15.2, 3.16.0, 3.17.0, 3.18.0, 3.19.0, 3.20.0, 3.21.0, 3.22.0, 3.22.1 veya 3.22.2 bekleniyor.",
        ));
    }
    if pc_transfer::run(&mut tty, &args)? {
        return Ok(());
    }
    let a = args.iter().map(String::as_str).collect::<Vec<_>>();
    if client::foreground(
        &a,
        |query| {
            let command = frame(&query.iter().map(|s| s.to_string()).collect::<Vec<_>>())?;
            tty.write_all(format!("{command}\r").as_bytes())?;
            read_reply(&mut tty)
        },
        |s| writeln!(io::stdout().lock(), "{s}"),
    )? {
        return Ok(());
    }
    let archive = if matches!(a.as_slice(), ["report", "export", _]) {
        Some(&args[2])
    } else {
        None
    };
    let cmd = frame(if archive.is_some() { &args[..2] } else { &args })?;
    tty.write_all(format!("{cmd}\r").as_bytes())?;
    let answer = read_reply(&mut tty)?;
    if answer.starts_with("error:")
        || answer.starts_with("ukerec:")
        || answer.starts_with("failed:")
    {
        return Err(err(&answer));
    }
    if let Some(target) = archive {
        use std::os::unix::fs::OpenOptionsExt;
        let bytes = archive_data(&answer)?;
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(target)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        return writeln!(io::stdout().lock(), "{} bayt • {target}", bytes.len());
    }
    writeln!(io::stdout().lock(), "{answer}")
}
fn main() {
    if let Err(e) = run() {
        if e.kind() != io::ErrorKind::BrokenPipe {
            eprintln!("ukerec PC • {e}");
            std::process::exit(1);
        }
    }
}

// A single fixed member. Never accept a name, an absolute path or a tar
// header from the serial device. Only the bounded aggregate can be exported.
fn archive_data(text: &str) -> io::Result<Vec<u8>> {
    if !text.starts_with("recovery=") || text.len() > 32768 {
        return Err(err("Geçerli bir Recovery özeti alınamadı."));
    }
    let mut buf = vec![0u8; 512];
    buf[..11].copy_from_slice(b"summary.txt");
    buf[100..108].copy_from_slice(b"0000600\0");
    for i in [108, 116] {
        buf[i..i + 8].copy_from_slice(b"0000000\0")
    }
    buf[124..136].copy_from_slice(format!("{:011o}\0", text.len() + 1).as_bytes());
    buf[136..148].copy_from_slice(b"00000000000\0");
    buf[148..156].fill(b' ');
    buf[156] = b'0';
    buf[257..265].copy_from_slice(b"ustar\000");
    let sum: usize = buf.iter().map(|&n| n as usize).sum();
    buf[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
    buf.extend_from_slice(text.as_bytes());
    buf.push(b'\n');
    buf.resize(buf.len().next_multiple_of(512) + 1024, 0);
    Ok(buf)
}
#[test]
fn private_report_member() {
    assert!(archive_data("failed").is_err());
    let bytes = archive_data("recovery=3.22.2\nslot=A").unwrap();
    let mut child = Command::new("/usr/bin/tar")
        .args(["-xOf", "-", "summary.txt"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(&bytes).unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success());
    assert_eq!(result.stdout, b"recovery=3.22.2\nslot=A\n");
}

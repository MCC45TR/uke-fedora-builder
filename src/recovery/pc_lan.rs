// SPDX-License-Identifier: MIT
//! PC-side only. OpenSSH handles authentication and known_hosts. These
//! actions neither start wireless services nor send Recovery commands.
use super::{err, io, Command};
use std::net::Ipv4Addr;
const HELP:&str="ukerec lan sftp HESAP@IP\nukerec lan pull HESAP@IP UZAK_DOSYA YEREL_DIZIN\nukerec lan push HESAP@IP YEREL_DOSYA UZAK_DIZIN\nukerec lan mount|unmount smb://SUNUCU/PAYLASIM | davs://SUNUCU/DIZIN | nfs://SUNUCU/DIZIN\nÖnce SFTP ile ekrandaki sunucu anahtarını doğrulayın. pull/push rsync gerektirir, var olan dosyaları atlar.";
fn safe_addr(a: &str) -> bool {
    let Some((user, ip)) = a.split_once('@') else {
        return false;
    };
    !user.is_empty()
        && user.len() <= 64
        && user != "root"
        && !user.starts_with('-')
        && user
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-.".contains(&b))
        && ip
            .parse::<Ipv4Addr>()
            .is_ok_and(|v| v.is_private() || v.is_link_local())
}
fn relative(p: &str) -> bool {
    p.len() < 1024
        && p.split('/').all(|s| {
            !s.is_empty()
                && !s.starts_with('-')
                && !matches!(s, "." | "..")
                && s.chars().all(|c| c.is_alphanumeric() || " ._-".contains(c))
        })
}
fn share(uri: &str) -> bool {
    let Some((kind, rest)) = uri.split_once("://") else {
        return false;
    };
    let Some((host, path)) = rest.split_once('/') else {
        return false;
    };
    matches!(kind, "smb" | "davs" | "nfs")
        && !host.is_empty()
        && host.len() <= 255
        && host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".-".contains(&b))
        && relative(path)
}
fn build(a: &[&str]) -> io::Result<Command> {
    match a {
        ["sftp", host] if safe_addr(host) => {
            let mut c = Command::new("/usr/bin/sftp");
            c.args([
                "-F",
                "/dev/null",
                "-oStrictHostKeyChecking=ask",
                "-oConnectTimeout=12",
                "-oForwardAgent=no",
                "-P",
                "22",
                host,
            ]);
            Ok(c)
        }
        [op @ ("pull" | "push"), host, from, to] if safe_addr(host) => {
            let (local, remote) = if *op == "push" {
                (from, to)
            } else {
                (to, from)
            };
            if !relative(remote) || local.is_empty() || local.contains(':') {
                return Err(err(HELP));
            }
            let remote = format!("{host}:{remote}");
            let path = std::fs::canonicalize(local)?;
            if (*op == "push" && !path.is_file()) || (*op == "pull" && !path.is_dir()) {
                return Err(err(HELP));
            }
            let mut c = Command::new("/usr/bin/rsync");
            c.args(["--protect-args","--ignore-existing","--partial-dir=.uke-partial","--info=progress2","--timeout=60",
                 "-e","/usr/bin/ssh -F /dev/null -oStrictHostKeyChecking=yes -oConnectTimeout=12 -oForwardAgent=no","--"]);
            if *op == "push" {
                c.arg(path).arg(format!("{remote}/"));
            } else {
                c.arg(remote).arg(path);
            }
            Ok(c)
        }
        [op @ ("mount" | "unmount"), uri] if share(uri) => {
            let mut c = Command::new("/usr/bin/gio");
            c.arg("mount");
            if *op == "unmount" {
                c.arg("--unmount");
            }
            c.arg(uri);
            Ok(c)
        }
        _ => Err(err(HELP)),
    }
}
pub(super) fn run(args: &[String]) -> io::Result<()> {
    if args.is_empty() || args == ["help"] {
        println!("{HELP}");
        return Ok(());
    }
    let mut cmd = build(&args.iter().map(String::as_str).collect::<Vec<_>>())?;
    if cmd.status()?.success() {
        Ok(())
    } else {
        Err(err(
            "Aktarım durdu. Erişim süresini, anahtarı ve bağlantıyı kontrol edin.",
        ))
    }
}
#[test]
fn local_transfer_rules() {
    for host in [
        "root@192.168.1.2",
        "-oX@192.168.1.2",
        "me@8.8.8.8",
        "me@bad",
        "test@a@192.168.1.2",
    ] {
        assert!(!safe_addr(host));
    }
    let host = "me@192.168.0.5";
    assert!(build(&["sftp", host]).is_ok());
    let cmd = build(&["pull", host, "Downloads/My file", "."]).unwrap();
    assert!(cmd.get_args().any(|a| a == "--ignore-existing"));
    for path in ["/etc", "../file", "a/../b", "a//x", "a;touch demo", "-e"] {
        assert!(!relative(path));
    }
    for uri in ["smb://nas/Shared", "davs://nas/share", "nfs://nas/share"] {
        assert!(share(uri));
    }
    assert!(!share("davs://secret@nas/share"));
    assert!(!share("http://nas/share"));
}

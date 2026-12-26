// SPDX-License-Identifier: MIT
//! Normal account only. This is a client-side exec, never a broker RPC.
//! No shell expansion, root execution or access to programs from the RAM jail.
use std::{
    io,
    os::unix::{fs::MetadataExt, process::CommandExt},
    process::Command,
};
const UTILS: &str = "\
7z 7zz adb age apropos awk b2sum badblocks blkid blockdev btrfs chgrp
chmod chown column comm cpio cryptsetup curl cut ddrescue debugfs df diff
dig dmesg du dumpe2fs evtest fastboot fd fdisk file find findmnt fmt
fold free fsck fuser getfacl grep gunzip gzip hexdump hostname htop hwinfo
img2simg iostat iotop iotop-c ip journalctl jq less ln locate losetup lpdump
ls lsattr lsblk lscpu lshw lsinput lsmod lsof lspci lsusb lz4 man
micro mkfs mktemp modinfo more mount mpstat nano netstat nice nmcli nslookup
openssl parted paste pgrep photorec pidof pidstat ping ps pstree readlink realpath
rename renice resize2fs rev rfkill rg rsync scp screen sed sensors setfacl
sfdisk sftp sgdisk sha256sum sha512sum shred shuf simg2img sort split ss ssh
sshfs stat strings sync systemctl tar testdisk time timeout tmux top tr
traceroute tree truncate tune2fs udevadm umount uname uniq unrar unxz unzip unzstd
uptime vim vmstat watch wget whereis which wipefs xargs xfs_repair xz zip
zstd";
// Do not launch script wrappers (in particular Python iotop or which).
fn native(path: &str) -> bool {
    use std::io::Read;
    let mut magic = [0; 4];
    std::fs::File::open(path)
        .and_then(|mut f| f.read_exact(&mut magic))
        .is_ok()
        && magic == *b"\x7fELF"
}
fn locate(tool: &str) -> Option<String> {
    if !UTILS.split_whitespace().any(|n| n == tool) {
        return None;
    }
    ["bin", "sbin"]
        .into_iter()
        .map(|bin| format!("/usr/{bin}/{tool}"))
        .find(|p| {
            std::fs::metadata(p).is_ok_and(|m| {
                m.is_file()
                    && m.uid() == 0
                    && m.mode() & 0o6022 == 0
                    && m.mode() & 0o111 != 0
                    && native(p)
            })
        })
}
fn network(a: &[&str]) -> io::Result<Vec<String>> {
    let args = match a {
        ["dns-test", host]
            if (1..=253).contains(&host.len())
                && host.split('.').all(|p| {
                    !p.is_empty()
                        && p.len() <= 63
                        && !p.starts_with('-')
                        && !p.ends_with('-')
                        && p.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
                }) =>
        {
            vec!["timeout", "15", "/usr/bin/getent", "ahosts", host]
        }
        ["speedtest", url]
            if url.starts_with("https://")
                && url.len() <= 2048
                && !url.contains(['@', '\r', '\n', ' ']) =>
        {
            vec![
                "curl",
                "-q",
                "--fail",
                "--silent",
                "--show-error",
                "--globoff",
                "--proto",
                "=https",
                "--connect-timeout",
                "8",
                "--max-time",
                "25",
                "--max-filesize",
                "16777216",
                "--output",
                "/dev/null",
                "--write-out",
                "bytes=%{size_download} bytes/s=%{speed_download} seconds=%{time_total}\\n",
                "--",
                url,
            ]
        }
        _ => return Err(io::ErrorKind::InvalidInput.into()),
    };
    Ok(args.into_iter().map(String::from).collect())
}
pub(super) fn run(a: &[&str]) -> io::Result<()> {
    let denied =
        || io::Error::other("requires the installed Fedora account in a live Recovery SSH session");
    unsafe extern "C" {
        fn getuid() -> u32;
        fn geteuid() -> u32;
    }
    let uid = unsafe { getuid() };
    if !(1000..65534).contains(&uid)
        || unsafe { geteuid() } != uid
        || std::env::var_os("SSH_CONNECTION").is_none()
    {
        return Err(denied());
    }
    let state = super::request(&["status", "--json"])?;
    if !state.contains("\"wifi\":true") || !state.contains("\"fedora_user\":true") {
        return Err(denied());
    }
    if a == ["linux", "list"] || a == ["linux"] {
        for t in UTILS.split_whitespace() {
            println!("{t}\t{}", locate(t).as_deref().unwrap_or("unavailable"));
        }
        return Ok(());
    }
    let args = if a[0] == "network" {
        network(&a[1..])?
    } else {
        a[1..].iter().map(|s| s.to_string()).collect()
    };
    let bin = locate(&args[0])
        .ok_or_else(|| io::Error::other("unavailable Fedora utility, see ukerec linux list"))?;
    unsafe extern "C" {
        fn prctl(op: i32, ...) -> i32;
    }
    if unsafe { prctl(38, 1usize, 0usize, 0usize, 0usize) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Err(Command::new(bin).args(&args[1..]).exec())
}
#[test]
fn local_tools_do_not_expand_paths() {
    for s in ["bash", "sh", "../bin/ls", "ls;id", "/bin/ls", ""] {
        assert!(locate(s).is_none());
    }
    assert!(network(&["dns-test", "bad domain"]).is_err());
    assert!(network(&["dns-test", "example.org"]).is_ok());
    assert!(network(&["speedtest", "file:///etc/hosts"]).is_err());
    assert!(network(&["speedtest", "https://example.org/fixture"]).is_ok());
}

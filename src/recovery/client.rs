// SPDX-License-Identifier: MIT
//! Bounded foreground operations. No watcher survives the requesting process.
use std::{io, thread, time::Duration};
const GROUPS: &[&str] = &[
    "help",
    "version",
    "status",
    "jobs",
    "result",
    "wait",
    "watch",
    "cancel",
    "capabilities",
    "boot",
    "doctor",
    "journal",
    "rpm",
    "repair",
    "disk",
    "luks",
    "partition",
    "test",
    "files",
    "backup",
    "dmesg",
    "pstore",
    "modules",
    "drivers",
    "firmware",
    "dt",
    "kernel",
    "report",
    "services",
    "wifi",
    "usb",
    "ssh",
    "cpu",
    "display",
    "update",
    "images",
    "install",
    "check",
    "diag",
    "reboot",
    "linux",
    "inspect",
    "systemctl",
    "dnf",
    "network",
    "gpu",
    "ram",
    "ufs",
    "battery",
    "charging",
    "touch",
    "audio",
    "bluetooth",
    "dsp",
    "regulators",
    "clocks",
    "thermal",
];
pub fn secret(a: &[&str]) -> bool {
    matches!(
        a,
        ["wifi", "connect" | "save" | "hidden" | "hidden-save", _, _]
            | ["ssh", "password", _]
            | ["backup", "usb" | "full" | "incremental" | "resume", _]
            | ["backup", "remote" | "browse", _, _]
            | ["backup", "diff", _, _, _]
            | ["backup", "restore-file", _, _, _, "CONFIRM", _]
    )
}
pub fn complete(prefix: &str) -> Vec<&'static str> {
    let suffix = prefix.strip_prefix("ukerec ").unwrap_or(prefix);
    let (group, word) = suffix.split_once(' ').unwrap_or(("", suffix));
    let list: &[&str] = match group {
        "" => GROUPS,
        "boot" => &[
            "list", "status", "reason", "timeline", "history", "panic", "verify", "rollback",
        ],
        "disk" => &[
            "list", "usage", "health", "errors", "check", "cleanup", "gpt",
        ],
        "partition" => &[
            "list",
            "internal",
            "map",
            "free",
            "verify",
            "create",
            "delete",
            "scan",
            "align-check",
            "backup-gpt",
            "restore-gpt",
            "compare",
            "visualize",
            "export",
            "import",
            "resize",
            "format",
        ],
        "test" => &[
            "all", "touch", "buttons", "display", "charging", "sensors", "pen", "keyboard",
            "rotation", "usb",
        ],
        "backup" => &[
            "full",
            "incremental",
            "status",
            "list",
            "verify",
            "browse",
            "estimate",
            "restore-file",
            "resume",
            "diff",
            "generations",
        ],
        "files" => &[
            "on", "ls", "free", "mkdir", "cp", "mv", "chmod", "status", "cancel", "pull", "push",
            "hash", "find",
        ],
        "repair" => &[
            "rpmdb",
            "selinux",
            "fstab",
            "desktop",
            "systemd",
            "network",
            "permissions",
            "packages",
            "initramfs",
            "bootloader",
        ],
        "network" => &["test", "reset", "dns-test", "speedtest"],
        "systemctl" => &["failed", "status", "list-units"],
        "dnf" => &["history", "check"],
        "cpu" => &["cores", "frequencies", "governor", "status", "auto", "save"],
        "gpu" => &["status", "frequencies"],
        "ram" | "audio" | "bluetooth" | "dsp" => &["status"],
        "ufs" => &["health", "gear"],
        "battery" => &["health", "cycles", "temperature"],
        "charging" => &["protocol"],
        "touch" => &["firmware"],
        "display" => &[
            "status",
            "rotate",
            "scale",
            "timeout",
            "brightness",
            "panel",
            "refresh-rate",
            "hz",
        ],
        "regulators" | "clocks" => &["list"],
        "thermal" => &["zones"],
        "usb" => &["speed"],
        "wifi" => &[
            "on",
            "off",
            "list",
            "scan",
            "connect",
            "save",
            "status",
            "profiles",
            "reconnect",
            "firmware",
            "signal",
            "diagnostics",
        ],
        "journal" => &["last", "errors", "failed", "boot", "kernel", "priority"],
        "rpm" => &["history", "broken", "verify", "list"],
        "luks" => &["status", "unlock"],
        "kernel" => &["config", "compare"],
        "report" => &["export", "diff"],
        "watch" => &["thermal", "power", "jobs"],
        _ => &[],
    };
    list.iter()
        .copied()
        .filter(|s| s.starts_with(word))
        .collect()
}
pub fn remember(s: &str) -> bool {
    let line = s;
    if !line
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b" -".contains(&b))
    {
        return false;
    }
    let mut words = line.split_ascii_whitespace();
    if matches!(
        line.trim(),
        "pwd"
            | "ls"
            | "ls -la"
            | "ls -lah"
            | "du -sh"
            | "df -h"
            | "date"
            | "help"
            | "free -h"
            | "uptime"
            | "id"
            | "whoami"
            | "uname -a"
            | "ps"
            | "top"
            | "mfetch"
            | "clear"
    ) {
        return true;
    }
    if words.next() != Some("ukerec") {
        return false;
    }
    let args = words.collect::<Vec<_>>();
    matches!(
        args.as_slice(),
        ["doctor"
            | "jobs"
            | "status"
            | "help"
            | "version"
            | "capabilities"
            | "result"
            | "pstore"
            | "dmesg"]
            | ["doctor", "--deep"]
            | [
                "wifi" | "ssh" | "files" | "display" | "cpu" | "backup",
                "status"
            ]
    ) || matches!(args.as_slice(),[g,x] if !matches!(*g,"wifi"|"files"|"backup"|"repair"|"luks") && complete(&format!("{g} ")).contains(x))
}
fn delta(old: &str, new: &str) -> String {
    let a: Vec<_> = old.lines().collect();
    let b: Vec<_> = new.lines().collect();
    let overlap = (1..=a.len().min(b.len()))
        .rev()
        .find(|&i| a[a.len() - i..] == b[..i])
        .unwrap_or(0);
    b[overlap..].join("\n")
}
pub fn foreground(
    a: &[&str],
    mut call: impl FnMut(&[&str]) -> io::Result<String>,
    mut emit: impl FnMut(&str) -> io::Result<()>,
) -> io::Result<bool> {
    let (query, follow, wait, n): (&[&str], _, _, _) = match a {
        ["watch", "power", ..] => (&["power"], false, false, a.get(2)),
        ["watch", "thermal", ..] => (&["thermal"], false, false, a.get(2)),
        ["watch", "jobs", ..] => (&["jobs"], false, false, a.get(2)),
        ["dmesg", "--follow" | "-w", ..] => (&["dmesg"], true, false, a.get(2)),
        ["wait", id, ..] => (&["job", id], false, true, a.get(2)),
        _ => return Ok(false),
    };
    if a.len() > 3 {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let count = match n {
        None => {
            if wait {
                12
            } else {
                5
            }
        }
        Some(v) => v
            .parse::<usize>()
            .ok()
            .filter(|n| (1..=12).contains(n))
            .ok_or_else(|| io::Error::other("sample count 1..12"))?,
    };
    let mut old = String::new();
    for i in 0..count {
        if i > 0 {
            thread::sleep(Duration::from_secs(1))
        }
        let s = call(query)?;
        if s.starts_with("error:") || s.starts_with("ukerec:") {
            return Err(io::Error::other(s));
        }
        if wait && s.starts_with("running") {
            continue;
        }
        let text = if follow { delta(&old, &s) } else { s.clone() };
        if !text.is_empty() {
            emit(&text)?
        }
        if wait {
            return Ok(true);
        }
        old = s;
    }
    if wait {
        emit("running; wait again for the final result")?
    }
    Ok(true)
}
#[test]
fn command_privacy() {
    assert!(!remember("ukerec wifi connect 1 password"));
    assert!(!remember("ukerec backup browse ID secret"));
    assert!(!remember("ukerec status; echo data"));
    assert!(remember("ukerec boot list"));
    assert_eq!(complete("ukerec partition cr"), ["create"]);
    assert_eq!(delta("a\nb\nc", "b\nc\nd"), "d");
    assert!(secret(&[
        "backup",
        "restore-file",
        "id",
        "foo",
        "bar",
        "CONFIRM",
        "--stdin"
    ]));
    assert!(foreground(&["watch", "power", "0"], |_| panic!(), |_| panic!()).is_err());
}

#[derive(Default)]
pub struct Editor {
    history: Vec<String>,
    index: usize,
    escape: u8,
    tail: usize,
}
impl Editor {
    pub(crate) fn tail_bytes(&self) -> usize {
        self.tail
    }
    pub fn save(&mut self, s: &str) {
        self.escape = 0;
        self.tail = 0;
        if s.trim() == "history -c" {
            self.history.clear()
        }
        if remember(s) && self.history.last().is_none_or(|v| v != s) {
            if self.history.len() == 16 {
                self.history.remove(0);
            }
            self.history.push(s.into())
        }
        self.index = self.history.len();
    }
    pub fn key(&mut self, k: u8, line: &mut Vec<u8>, out: &mut impl io::Write) -> io::Result<bool> {
        // This is also a no-echo command transport. Never repaint arbitrary
        // input (a Wi-Fi or backup passphrase could be under the cursor).
        let visible = line.is_empty() || std::str::from_utf8(line).is_ok_and(remember);
        if self.escape == 3 {
            self.escape = 0;
            if k == b'~' && self.tail != 0 {
                let at = line.len().saturating_sub(self.tail);
                let end = (at + 1..line.len())
                    .find(|&i| line[i] & 0xc0 != 0x80)
                    .unwrap_or(line.len());
                line.drain(at..end);
                self.tail = line.len() - at;
            }
            return Ok(true);
        }
        if self.escape == 2 && k == b'3' {
            self.escape = 3;
            return Ok(true);
        }
        let k = if self.escape == 2 {
            match k {
                b'H' => {
                    self.escape = 0;
                    1
                }
                b'F' => {
                    self.escape = 0;
                    5
                }
                b'D' => {
                    self.escape = 0;
                    2
                }
                b'C' => {
                    self.escape = 0;
                    6
                }
                _ => k,
            }
        } else {
            k
        };
        let cursor = line.len().saturating_sub(self.tail);
        let previous = |at: usize| (0..at).rev().find(|&i| line[i] & 0xc0 != 0x80).unwrap_or(0);
        let next = |at: usize| {
            (at + 1..line.len())
                .find(|&i| line[i] & 0xc0 != 0x80)
                .unwrap_or(line.len())
        };
        if self.escape == 0 {
            match k {
                3 | 21 => {
                    line.clear();
                    self.tail = 0;
                    self.index = self.history.len();
                    return out.write_all(b"\r\x1b[K$ ").map(|_| true);
                }
                12 => {
                    out.write_all(b"\x1b[2J\x1b[H$ ")?;
                    if visible {
                        out.write_all(line)?
                    }
                    return Ok(true);
                }
                18 => {
                    // Search the allowlist only. The current input is never
                    // echoed or copied into history by reverse search.
                    if let Ok(prefix) = std::str::from_utf8(line) {
                        let again = self.history.get(self.index).is_some_and(|s| s == prefix);
                        let query = if again { "" } else { prefix };
                        if let Some(i) = self.history[..self.index]
                            .iter()
                            .rposition(|v| v.starts_with(query))
                        {
                            self.index = i;
                            self.tail = 0;
                            *line = self.history[i].as_bytes().to_vec();
                            out.write_all(b"\r\x1b[K$ ")?;
                            out.write_all(line)?;
                        }
                    }
                    return Ok(true);
                }
                1 | 2 | 5 | 6 => {
                    let target = match k {
                        1 => 0,
                        2 => previous(cursor),
                        5 => line.len(),
                        _ => next(cursor),
                    };
                    self.tail = line.len() - target;
                    if visible {
                        out.write_all(b"\r\x1b[K$ ")?;
                        out.write_all(line)?;
                        if self.tail > 0 {
                            write!(out, "\x1b[{}D", self.tail)?
                        }
                    }
                    return Ok(true);
                }
                8 | 127 => {
                    line.drain(previous(cursor)..cursor);
                    return Ok(true);
                }
                32..=126 | 128..=255 if self.tail != 0 => {
                    if line.len() >= 512 {
                        return Err(io::ErrorKind::InvalidInput.into());
                    }
                    line.insert(cursor, k);
                    return Ok(true);
                }
                _ => (),
            }
        }
        if self.escape != 0 {
            let state = std::mem::take(&mut self.escape);
            if state == 1 && k == b'[' {
                self.escape = 2;
                return Ok(true);
            }
            if state == 2
                && matches!(k, b'A' | b'B')
                && (line.is_empty() || std::str::from_utf8(line).is_ok_and(remember))
            {
                self.tail = 0;
                self.index = if k == b'A' {
                    self.index.saturating_sub(1)
                } else {
                    (self.index + 1).min(self.history.len())
                };
                *line = self
                    .history
                    .get(self.index)
                    .cloned()
                    .unwrap_or_default()
                    .into_bytes();
                out.write_all(b"\r\x1b[K$ ")?;
                out.write_all(line)?;
            }
            return Ok(true);
        }
        if k == 27 {
            self.escape = 1;
            return Ok(true);
        }
        if k != 9 {
            return Ok(false);
        }
        let Ok(s) = std::str::from_utf8(line) else {
            return Ok(true);
        };
        if self.tail != 0 {
            return Ok(true);
        }
        let matches = if s.starts_with("ukerec ") {
            complete(s)
        } else if s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            "ukerec help man apropos alias unalias history echo printf pwd ls cd cp mv rm mkdir touch rmdir stat find du df tree cat less more nano grep sed awk jq xargs rg fd locate fmt rename strings fold rev whereis which sync column paste split shuf diff comm cmp sort head tail cut tr wc tee seq uniq base64 sha256sum sha512sum b2sum gzip gunzip tar hexdump file readlink realpath chmod truncate mktemp time timeout sleep clear date reboot top htop ip uname free ps dmesg lsblk lsusb uptime vmstat iostat mpstat pidstat lsmod modinfo lscpu lspci sensors blkid parted ss jobs exit".split_whitespace().filter(|v|v.starts_with(s)).collect()
        } else {
            return Ok(true);
        };
        if matches.len() == 1 {
            let suffix = &matches[0][s.rsplit(' ').next().unwrap_or("").len()..];
            let extra = format!("{suffix} ");
            if line.len() + extra.len() <= 512 {
                line.extend_from_slice(extra.as_bytes());
                out.write_all(extra.as_bytes())?
            }
        } else if !matches.is_empty() {
            write!(out, "\r\n{}\r\n$ {s}", matches.join(" "))?
        }
        Ok(true)
    }
}
#[test]
fn editor_never_echoes_secrets() {
    let mut ed = Editor::default();
    ed.save("ukerec boot status");
    ed.save("ukerec wifi connect 1 xyz");
    let mut line = vec![];
    let mut out = vec![];
    for k in b"\x1b[A" {
        assert!(ed.key(*k, &mut line, &mut out).unwrap())
    }
    assert_eq!(line, b"ukerec boot status");
    line = b"ukerec wifi connect 1 xyz".to_vec();
    ed.key(9, &mut line, &mut out).unwrap();
    assert!(!out.windows(3).any(|v| v == b"xyz"));
}

#[test]
fn serial_cursor_and_cancel() {
    let mut ed = Editor::default();
    let mut line = b"pWd".to_vec();
    let mut out = Vec::new();
    for &k in b"\x01\x06\x06\x7fw\x05" {
        assert!(ed.key(k, &mut line, &mut out).unwrap());
    }
    assert_eq!(line, b"pwd");
    ed.save("pwd");
    line = b"ukerec ssh password test-secret".to_vec();
    for k in [1, 5, 12, 18, 3] {
        assert!(ed.key(k, &mut line, &mut out).unwrap())
    }
    assert!(!String::from_utf8(out).unwrap().contains("secret"));
    assert!(line.is_empty());
    ed.key(18, &mut line, &mut io::sink()).unwrap();
    assert_eq!(line, b"pwd");
    ed.save("ls");
    line = b"pw".to_vec();
    ed.key(18, &mut line, &mut io::sink()).unwrap();
    assert_eq!(line, b"pwd");
    ed.save("history -c");
    line.clear();
    ed.key(18, &mut line, &mut io::sink()).unwrap();
    assert!(line.is_empty());
}

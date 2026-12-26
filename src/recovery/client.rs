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
    "ssh",
    "cpu",
    "display",
    "update",
    "images",
    "check",
    "diag",
    "reboot",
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
            "list", "internal", "map", "free", "verify", "create", "delete",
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
        "repair" => &["rpmdb", "selinux", "fstab", "desktop"],
        "wifi" => &[
            "on", "off", "list", "scan", "connect", "save", "status", "profiles",
        ],
        "journal" => &["last", "errors", "failed"],
        "rpm" => &["history", "broken"],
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
        ["dmesg", "--follow", ..] => (&["dmesg"], true, false, a.get(2)),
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
}
impl Editor {
    pub fn save(&mut self, s: &str) {
        if remember(s) && self.history.last().is_none_or(|v| v != s) {
            if self.history.len() == 16 {
                self.history.remove(0);
            }
            self.history.push(s.into())
        }
        self.index = self.history.len();
    }
    pub fn key(&mut self, k: u8, line: &mut Vec<u8>, out: &mut impl io::Write) -> io::Result<bool> {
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
        if !s.starts_with("ukerec ") {
            return Ok(true);
        }
        let matches = complete(s);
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

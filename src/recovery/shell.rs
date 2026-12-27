// SPDX-License-Identifier: MIT
// The only caller runs in a fresh nodev,nosuid,noexec tmpfs chroot after
// dropping all groups and privileges. No external program or symlink creation.
use super::diag;
#[path = "shell_binary.rs"]
mod binary;
#[path = "shell_extra.rs"]
mod extra;
#[path = "shell_files.rs"]
mod files;
#[path = "shell_terminal.rs"]
pub(crate) mod local;
#[path = "shell_pattern.rs"]
mod pattern;
#[path = "shell_session.rs"]
mod session;
#[path = "shell_text.rs"]
pub(crate) mod text;
pub(super) use session::Session;
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::{fs::MetadataExt, net::UnixDatagram},
    path::{Path, PathBuf},
};
type Result<T> = io::Result<T>;
const LIMIT: usize = 65536;
const HELP: &str = "Uke Recovery Rust shell | dynamic private RAM | exit clears files
pwd cd ls [-lahdrS] mkdir [-p] rmdir touch stat cp mv rm cat write append tee [-a]
echo [-n] printf (%s, \\n, \\t) seq true false basename dirname realpath test
head tail [-n N] wc [-lwc] grep [-FirEoncwv] [-C N] cut -dX -fN sort [-urn] uniq [-c]
tr FROM TO | sed [-nE] '2,4p' '/error/d' 's/old/new/g' | rev tac nl join
awk [-F SEP] 'NR>1 {print $1,$2*3}' | jq [-r] '.key[0]' | xargs [-n N] COMMAND
less more [-n N] | nano FILE | split [-l N] [FILE [PREFIX]] | shuf [-n N]
find PATH [-name GLOB] [-type f|d] [-size +Nc] | tree [-L N] | du -sh * | df -hi
chmod 600 FILE | truncate -s BYTES FILE | mktemp [-d] | sync | readlink -f PATH
history [-c] | alias NAME='COMMAND FLAGS' | unalias NAME | echo $? | man apropos
time COMMAND | timeout SECONDS COMMAND | sleep SECONDS (max 5)
diff [-uq] comm [-123] cmp sha256sum sha512sum b2sum [-c] hexdump -C
tar -czf/-tf/-xf gzip gunzip (new RAM files only)
base64 [-d] hex strings od du df find tree date +%s id whoami
diag wifi power cpu usb log ps uname uptime free lsmod lsblk ip link sensors lsusb
ssh-key ssh-ed25519 PUBLIC_BLOB   (confirm fingerprint on tablet)
reboot [check] [system|linux|android|A|B|recovery|fastboot|bootloader|rescue|poweroff]
help ukerec | which type clear reset who groups hostname arch nproc uname -a
rg [-inF] PATTERN [PATH] | fd PATTERN [PATH] | locate TEXT | whereis NAME
fmt [-w N] | rename FROM TO FILE | column expand xxd awk '{print $1}' fold -w N paste basename dirname
upper lower trim sum min max avg count dos2unix comm file readlink
top htop ps aux pstree pgrep pidof lsof fuser free -h vmstat iostat mpstat pidstat
dmesg -T -w --level lsmod modinfo lscpu lsusb -t lspci lsinput evtest sensors rfkill
ip route addr neigh ss netstat lsblk -f blkid findmnt fdisk -l parted print blockdev --getsize64
display input routes sockets interrupts pressure vmstat diskstats cpufreq battery loadavg
ukerec help | mfetch | jobs | services | rotation | network | memory | mounts | thermal | storage
Serial keys: Tab completion, arrows, Ctrl+A/E start/end, Ctrl+R history, Ctrl+C cancel input, Ctrl+L clear.
RAM only: no chown, links, external programs or shell scripts.
Quotes, escapes, | < > >> ; && ||. UTF-8. 512-byte commands. 64 KiB per stage.";
fn bad() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidInput,
        "invalid arguments or syntax (help)",
    )
}
fn check(b: bool) -> Result<()> {
    session::tick()?;
    if b {
        Ok(())
    } else {
        Err(bad())
    }
}
fn limit(n: usize) -> Result<()> {
    session::tick()?;
    if n <= LIMIT {
        Ok(())
    } else {
        Err(io::Error::other("64 KiB limit"))
    }
}
fn push(out: &mut String, s: &str) -> Result<()> {
    limit(out.len() + s.len())?;
    out.push_str(s);
    Ok(())
}
fn row(out: &mut String, s: &str) -> Result<()> {
    push(out, s)?;
    push(out, "\n")
}
fn number(s: &str) -> Result<usize> {
    s.parse().map_err(|_| bad())
}
#[derive(Default)]
struct Stage {
    args: Vec<String>,
    input: Option<String>,
    output: Option<(String, bool)>,
    next: String,
}
fn parse(text: &str) -> Result<Vec<Stage>> {
    check(text.len() <= 512 && !text.chars().any(|c| c.is_control() && c != '\t'))?;
    let mut result = Vec::new();
    let mut chars = text.chars().peekable();
    let mut stage = Stage::default();
    let mut redirect = String::new();
    while let Some(&c) = chars.peek() {
        if c.is_whitespace() {
            chars.next();
            continue;
        }
        if "|<>&;".contains(c) {
            check(redirect.is_empty())?;
            chars.next();
            let mut op = c.to_string();
            if matches!(c, '>' | '|' | '&') && chars.peek() == Some(&c) {
                chars.next();
                op.push(c);
            }
            if matches!(c, '<' | '>') {
                redirect = op;
                continue;
            }
            check(!stage.args.is_empty() && op != "&" && result.len() < 15)?;
            stage.next = op;
            result.push(std::mem::take(&mut stage));
            continue;
        }
        let mut word = String::new();
        let mut quote = None;
        while let Some(&ch) = chars.peek() {
            if quote.is_none() && (ch.is_whitespace() || "|<>&;".contains(ch)) {
                break;
            }
            chars.next();
            if quote == Some(ch) {
                quote = None;
                continue;
            }
            if quote.is_none() && matches!(ch, '\'' | '"') {
                quote = Some(ch);
                continue;
            }
            if ch == '$' && quote != Some('\'') && chars.next_if_eq(&'?').is_some() {
                word.push('\x01');
                continue;
            }
            if ch == '\\' && quote != Some('\'') {
                let next = chars.next().ok_or_else(bad)?;
                if quote.is_some() && !matches!(next, '\\' | '"') {
                    word.push('\\');
                }
                word.push(next);
            } else {
                word.push(ch);
            }
        }
        check(quote.is_none())?;
        match redirect.as_str() {
            "<" => check(stage.input.replace(word).is_none())?,
            ">" | ">>" => check(stage.output.replace((word, redirect == ">>")).is_none())?,
            _ => stage.args.push(word),
        }
        redirect.clear();
    }
    check(redirect.is_empty() && !stage.args.is_empty())?;
    result.push(stage);
    Ok(result)
}
struct Shell<'a> {
    session: &'a mut Session,
    root: &'a Path,
    dir: &'a mut String,
    ipc: Option<&'a UnixDatagram>,
}
impl Shell<'_> {
    fn path(&self, s: &str) -> Result<PathBuf> {
        check(!s.is_empty())?;
        let p = crate::console::normalized(self.dir, s)?;
        // Bound traversal depth even after a series of renames.
        check(p.split('/').count() <= 64)?;
        self.checked_path(&p)
    }
    fn name(&self, path: &Path) -> Result<String> {
        Ok(format!(
            "/{}",
            path.strip_prefix(self.root).map_err(|_| bad())?.display()
        ))
    }
    fn read(&self, s: &str) -> Result<String> {
        let mut v = String::new();
        File::open(self.path(s)?)?
            .take(LIMIT as u64 + 1)
            .read_to_string(&mut v)?;
        limit(v.len())?;
        Ok(v)
    }
    fn save(&self, s: &str, append: bool, data: &str) -> Result<()> {
        let path = self.path(s)?;
        limit(
            data.len()
                + if append {
                    path.metadata().map_or(0, |m| m.len() as usize)
                } else {
                    0
                },
        )?;
        OpenOptions::new()
            .create(true)
            .write(true)
            .append(append)
            .truncate(!append)
            .open(path)?
            .write_all(data.as_bytes())
    }
    fn source(&self, files: &[&str], stdin: &str) -> Result<String> {
        if files.is_empty() {
            return Ok(stdin.to_string());
        }
        let mut data = String::new();
        for f in files {
            if *f == "-" {
                push(&mut data, stdin)?
            } else {
                push(&mut data, &self.read(f)?)?
            }
        }
        Ok(data)
    }
    fn execute(&mut self, cmd: &str, mut a: &[&str], stdin: &str) -> Result<String> {
        let mut out = String::new();
        if matches!(cmd, "ls" | "du" | "df" | "find" | "tree" | "stat") {
            return self.list(cmd, a);
        }
        if let Some(result) = self.local_report(cmd, a) {
            return result;
        }
        if let Some(result) = diag::extended(cmd, a, self.ipc.is_some()) {
            return Ok(result? + "\n");
        }
        if let Some(code) = diag::command(cmd) {
            check(a.is_empty() || matches!((cmd, a), ("ip", ["link"]) | ("uname", ["-a"])))?;
            return Ok(match self.ipc {
                Some(sock) => diag::query(sock, code)?,
                None => diag::report(code).ok_or_else(bad)?,
            } + "\n");
        }
        match cmd {
            "fmt" | "fd" | "locate" | "rg" | "rename" | "strings" => {
                return self.extra(cmd, a, stdin)
            }
            "sha256sum" | "sha512sum" | "b2sum" | "hexdump" | "gzip" | "gunzip" | "tar" => {
                return self.binary(cmd, a, stdin)
            }
            "chmod" | "chown" | "ln" | "truncate" | "mktemp" | "sync" => {
                return self.modify(cmd, a)
            }
            "grep" | "sed" | "awk" | "comm" | "diff" | "split" | "shuf" | "jq" => {
                return self.text(cmd, a, stdin)
            }
            "xargs" | "time" | "timeout" | "sleep" | "alias" | "unalias" | "history" | "nano"
            | "more" | "less" | "apropos" => return self.interactive(cmd, a, stdin),
            "readlink" if a.first() == Some(&"-f") => {
                check(a.len() >= 2)?;
                for name in &a[1..] {
                    let p = self.path(name)?;
                    if p != self.root {
                        check(p.parent().is_some_and(Path::is_dir))?
                    }
                    row(&mut out, &self.name(&p)?)?
                }
            }
            "reboot" => {
                let mut args = vec!["reboot"];
                args.extend_from_slice(a);
                row(&mut out, &crate::control::request(&args)?)?
            }
            "ukerec" => row(&mut out, &crate::control::request(a)?)?,
            "jobs" => row(&mut out, &crate::control::request(&["ps"])?)?,
            "help" | "man" if a == ["ukerec"] => row(&mut out, crate::control::HELP)?,
            "help" | "man" if !a.is_empty() => {
                let entry = HELP
                    .lines()
                    .find(|line| line.split_whitespace().any(|word| Some(&word) == a.first()))
                    .ok_or_else(bad)?;
                row(&mut out, entry)?;
            }
            "help" | "man" => row(&mut out, HELP)?,
            "type" | "which" | "whereis" => {
                for name in a {
                    check(
                        diag::command(name).is_some()
                            || HELP.split_whitespace().any(|w| w == *name),
                    )?;
                    row(&mut out, &format!("{name}: Rust builtin"))?;
                }
            }
            "clear" | "reset" => out.push_str(&"\n".repeat(32)),
            "arch" => row(&mut out, std::env::consts::ARCH)?,
            "hostname" => row(&mut out, "uke-recovery")?,
            "nproc" => row(
                &mut out,
                &std::thread::available_parallelism()?.get().to_string(),
            )?,
            "groups" | "who" => {
                unsafe extern "C" {
                    fn getuid() -> u32;
                    fn getgid() -> u32;
                }
                row(
                    &mut out,
                    &unsafe {
                        if cmd == "who" {
                            getuid()
                        } else {
                            getgid()
                        }
                    }
                    .to_string(),
                )?;
            }
            "file" | "readlink" => {
                for name in a {
                    let path = self.path(name)?;
                    let m = fs::symlink_metadata(&path)?;
                    if cmd == "readlink" {
                        check(m.file_type().is_symlink())?;
                        row(&mut out, &fs::read_link(path)?.to_string_lossy())?;
                    } else {
                        let kind = if m.is_dir() {
                            "directory"
                        } else if m.len() == 0 {
                            "empty"
                        } else if self.read(name).is_ok() {
                            "UTF-8 text"
                        } else {
                            "data"
                        };
                        row(&mut out, &format!("{name}: {kind}"))?;
                    }
                }
            }
            "paste" => {
                check(a.len() == 2)?;
                let (x, y) = (self.read(a[0])?, self.read(a[1])?);
                let mut left = x.lines();
                let mut right = y.lines();
                loop {
                    let (l, r) = (left.next(), right.next());
                    if l.is_none() && r.is_none() {
                        break;
                    }
                    row(
                        &mut out,
                        &format!("{}\t{}", l.unwrap_or(""), r.unwrap_or("")),
                    )?;
                }
            }
            "true" => {}
            "false" => return Err(io::Error::other("false")),
            "pwd" => row(&mut out, &format!("/{}", self.dir))?,
            "id" | "whoami" => {
                unsafe extern "C" {
                    fn getuid() -> u32;
                    fn getgid() -> u32;
                }
                let (u, g) = unsafe { (getuid(), getgid()) };
                row(
                    &mut out,
                    &if cmd == "id" {
                        format!("uid={u} gid={g}")
                    } else {
                        u.to_string()
                    },
                )?;
            }
            "date" => {
                check(matches!(a, [] | ["+%s"]))?;
                row(
                    &mut out,
                    &std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map_err(io::Error::other)?
                        .as_secs()
                        .to_string(),
                )?;
            }
            "ssh-key" => {
                let line = a.join(" ");
                crate::remote::pairing::fingerprint(&line).ok_or_else(bad)?;
                self.ipc
                    .ok_or_else(bad)?
                    .send(format!("K{line}").as_bytes())?;
                let mut buf = [0; 256];
                let n = self.ipc.ok_or_else(bad)?.recv(&mut buf)?;
                row(&mut out, std::str::from_utf8(&buf[..n]).map_err(|_| bad())?)?;
            }
            "cd" => {
                check(a.len() <= 1)?;
                let p = self.path(a.first().unwrap_or(&"/"))?;
                check(p.is_dir())?;
                *self.dir = self.name(&p)?[1..].to_owned();
            }
            "echo" => {
                let quiet = a.first() == Some(&"-n");
                out = a[usize::from(quiet)..].join(" ");
                if !quiet {
                    out.push('\n')
                }
            }
            "printf" => {
                let (fmt, values) = a.split_first().ok_or_else(bad)?;
                let mut args = values.iter().peekable();
                loop {
                    let mut used = false;
                    let mut f = fmt.chars();
                    while let Some(c) = f.next() {
                        match c {
                            '%' => match f.next() {
                                Some('s') => {
                                    used = true;
                                    push(&mut out, args.next().unwrap_or(&""))?
                                }
                                Some('%') => out.push('%'),
                                _ => return Err(bad()),
                            },
                            '\\' => out.push(match f.next() {
                                Some('n') => '\n',
                                Some('t') => '\t',
                                Some('e') if self.session.reports.is_some() => '\x1b',
                                Some('\\') => '\\',
                                _ => return Err(bad()),
                            }),
                            _ => out.push(c),
                        }
                    }
                    if !used || args.peek().is_none() {
                        break;
                    }
                }
            }
            "seq" => {
                let nums = a
                    .iter()
                    .map(|x| x.parse::<i64>().map_err(|_| bad()))
                    .collect::<Result<Vec<_>>>()?;
                let (mut n, step, end) = match nums[..] {
                    [n] => (1, 1, n),
                    [x, y] => (x, 1, y),
                    [x, y, z] if y != 0 => (x, y, z),
                    _ => return Err(bad()),
                };
                while if step > 0 { n <= end } else { n >= end } {
                    row(&mut out, &n.to_string())?;
                    let Some(next) = n.checked_add(step) else {
                        break;
                    };
                    n = next;
                }
            }
            "basename" | "dirname" | "realpath" => {
                check(a.len() == 1)?;
                let p = Path::new(a[0]);
                let value = match cmd {
                    "basename" => p
                        .file_name()
                        .and_then(|v| v.to_str())
                        .unwrap_or("/")
                        .to_string(),
                    "dirname" => p
                        .parent()
                        .filter(|s| !s.as_os_str().is_empty())
                        .unwrap_or(Path::new("."))
                        .display()
                        .to_string(),
                    _ => self.name(&self.path(a[0])?)?,
                };
                row(&mut out, &value)?;
            }
            "test" => {
                check(a.len() == 2)?;
                let p = self.path(a[1])?;
                if !match a[0] {
                    "-f" => p.is_file(),
                    "-d" => p.is_dir(),
                    "-e" => p.exists(),
                    "-s" => p.metadata().is_ok_and(|m| m.len() > 0),
                    _ => return Err(bad()),
                } {
                    return Err(io::Error::other("false"));
                }
            }
            "mkdir" | "touch" | "rm" | "rmdir" => {
                let parents = cmd == "mkdir" && a.first() == Some(&"-p");
                if parents {
                    a = &a[1..];
                }
                check(!a.is_empty() && !a.iter().any(|s| s.starts_with('-')))?;
                for file in a {
                    let p = self.path(file)?;
                    check(p != self.root)?;
                    match cmd {
                        "mkdir" if parents => fs::create_dir_all(p)?,
                        "mkdir" => fs::create_dir(p)?,
                        "touch" => OpenOptions::new()
                            .create(true)
                            .append(true)
                            .open(p)?
                            .set_modified(std::time::SystemTime::now())?,
                        "rm" => fs::remove_file(p)?,
                        _ => {
                            check(!self.path(".")?.starts_with(&p))?;
                            fs::remove_dir(p)?;
                        }
                    }
                }
            }
            "write" | "append" => {
                check(a.len() >= 2)?;
                self.save(a[0], cmd == "append", &(a[1..].join(" ") + "\n"))?;
            }
            "tee" => {
                let append = a.first() == Some(&"-a");
                if append {
                    a = &a[1..];
                }
                for f in a {
                    self.save(f, append, stdin)?;
                }
                out = stdin.into();
            }
            "cp" | "mv" => {
                let flags = files::flags(&mut a, "n")?;
                check(a.len() == 2)?;
                let src = self.path(a[0])?;
                let mut dst = self.path(a[1])?;
                if dst.is_dir() {
                    dst.push(src.file_name().ok_or_else(bad)?);
                    dst = self.path(&self.name(&dst)?)?;
                }
                check(src != dst && src.is_file() && src.metadata()?.len() <= LIMIT as u64)?;
                if flags.contains('n') && dst.try_exists()? {
                    return Ok(out);
                }
                if cmd == "cp" {
                    fs::copy(src, dst)?;
                } else {
                    fs::rename(src, dst)?;
                }
            }
            "cmp" => {
                check(a.len() == 2)?;
                if self.read(a[0])? != self.read(a[1])? {
                    return Err(io::Error::other("files differ"));
                }
            }
            _ => return self.filter(cmd, a, stdin),
        }
        limit(out.len())?;
        Ok(out)
    }
    fn filter(&self, cmd: &str, mut a: &[&str], stdin: &str) -> Result<String> {
        let mut out = String::new();
        let mut flags = "";
        if matches!(cmd, "sort" | "wc" | "uniq" | "base64" | "head" | "tail")
            && a.first().is_some_and(|s| s.starts_with('-') && s.len() > 1)
        {
            flags = &a[0][1..];
            a = &a[1..];
        }
        let mut arg = || {
            let (v, rest) = a.split_first().ok_or_else(bad)?;
            a = rest;
            Ok::<_, io::Error>(*v)
        };
        let mut n = 10;
        let (p, q) = match cmd {
            "head" | "tail" => {
                if !flags.is_empty() {
                    n = number(if flags == "n" { arg()? } else { flags })?;
                }
                ("", "")
            }

            "fold" => {
                check(arg()? == "-w")?;
                n = number(arg()?)?;
                check((1..=4096).contains(&n))?;
                ("", "")
            }
            "upper" | "lower" | "trim" | "sum" | "min" | "max" | "avg" | "count" | "dos2unix"
            | "xxd" | "column" | "expand" => ("", ""),
            "tr" | "cut" => (arg()?, arg()?),
            "cat" | "sort" | "uniq" | "wc" | "rev" | "tac" | "nl" | "join" | "hex" | "od"
            | "base64" => ("", ""),
            _ => return Err(io::Error::other("unknown command (help)")),
        };
        let data = self.source(a, stdin)?;
        let lines = || data.lines();
        match cmd {
            "cat" => out = data,
            "upper" => out = data.to_uppercase(),
            "lower" => out = data.to_lowercase(),
            "count" => row(&mut out, &data.lines().count().to_string())?,
            "trim" => {
                for l in data.lines() {
                    row(&mut out, l.trim())?
                }
            }
            "expand" => out = data.replace('\t', "        "),
            "dos2unix" => out = data.replace("\r\n", "\n"),
            "column" => {
                for line in data.lines() {
                    row(
                        &mut out,
                        &line.split_whitespace().collect::<Vec<_>>().join("\t"),
                    )?;
                }
            }
            "fold" => {
                for line in data.lines() {
                    for part in line.chars().collect::<Vec<_>>().chunks(n) {
                        row(&mut out, &part.iter().collect::<String>())?;
                    }
                }
            }
            "sum" | "min" | "max" | "avg" => {
                let mut value = 0f64;
                let mut num = 0;
                for v in data.split_whitespace() {
                    let x = v.parse::<f64>().map_err(|_| bad())?;
                    check(x.is_finite())?;
                    value = match cmd {
                        "min" if num > 0 => value.min(x),
                        "max" if num > 0 => value.max(x),
                        "min" | "max" => x,
                        _ => value + x,
                    };
                    num += 1;
                }
                check(num > 0 && value.is_finite())?;
                if cmd == "avg" {
                    value /= num as f64;
                }
                row(&mut out, &value.to_string())?;
            }
            "head" => {
                for s in lines().take(n) {
                    row(&mut out, s)?
                }
            }
            "tail" => {
                for s in lines().skip(lines().count().saturating_sub(n)) {
                    row(&mut out, s)?
                }
            }
            "wc" => {
                check(flags.chars().all(|c| "lwc".contains(c)))?;
                let mut counts = vec![];
                for (k, v) in [
                    ('l', data.matches('\n').count()),
                    ('w', data.split_whitespace().count()),
                    ('c', data.len()),
                ] {
                    if flags.is_empty() || flags.contains(k) {
                        counts.push(v.to_string());
                    }
                }
                row(&mut out, &counts.join(" "))?;
            }
            "cut" => {
                let delim = p
                    .strip_prefix("-d")
                    .filter(|s| s.chars().count() == 1)
                    .ok_or_else(bad)?;
                n = number(q.strip_prefix("-f").ok_or_else(bad)?)?
                    .checked_sub(1)
                    .ok_or_else(bad)?;
                for s in lines() {
                    row(&mut out, s.split(delim).nth(n).unwrap_or(""))?;
                }
            }
            "tr" => {
                let parts = |s: &str| match s {
                    "a-z" | "[:lower:]" => "abcdefghijklmnopqrstuvwxyz".to_owned(),
                    "A-Z" | "[:upper:]" => "ABCDEFGHIJKLMNOPQRSTUVWXYZ".to_owned(),
                    _ => s.replace("\\n", "\n").replace("\\t", "\t"),
                };
                let map: std::collections::HashMap<_, _> =
                    parts(p).chars().zip(parts(q).chars()).collect();
                for c in data.chars() {
                    out.push(*map.get(&c).unwrap_or(&c));
                }
            }
            "sort" => {
                check(flags.chars().all(|c| "rnu".contains(c)))?;
                let mut v: Vec<_> = lines().collect();
                v.sort_unstable();
                if flags.contains('n') {
                    v.sort_by_key(|s| s.parse::<i64>().unwrap_or(0));
                }
                if flags.contains('u') {
                    v.dedup();
                }
                if flags.contains('r') {
                    v.reverse();
                }
                for s in v {
                    row(&mut out, s)?;
                }
            }
            "uniq" => {
                check(matches!(flags, "" | "c"))?;
                let mut iter = lines().peekable();
                while let Some(s) = iter.next() {
                    let mut count = 1;
                    while iter.next_if_eq(&s).is_some() {
                        count += 1;
                    }
                    if flags == "c" {
                        push(&mut out, &format!("{count} "))?;
                    }
                    row(&mut out, s)?;
                }
            }
            "nl" => {
                for (i, s) in lines().enumerate() {
                    row(&mut out, &format!("{}\t{s}", i + 1))?
                }
            }
            "rev" => {
                for s in lines() {
                    row(&mut out, &s.chars().rev().collect::<String>())?
                }
            }
            "tac" => {
                for s in lines().rev() {
                    row(&mut out, s)?
                }
            }
            "join" => row(&mut out, &lines().collect::<Vec<_>>().join(" "))?,
            "xxd" | "hex" | "od" => {
                for chunk in data.as_bytes().chunks(16) {
                    for c in chunk {
                        push(&mut out, &format!("{c:02x} "))?;
                    }
                    push(&mut out, "\n")?;
                }
            }
            "base64" => {
                unsafe extern "C" {
                    fn EVP_DecodeBlock(out: *mut u8, data: *const u8, len: i32) -> i32;
                    fn EVP_EncodeBlock(out: *mut u8, data: *const u8, len: i32) -> i32;
                }
                let mut buf = vec![0; 4 * data.len().div_ceil(3) + 4];
                let len = if flags == "d" {
                    let s = data.trim();
                    check(s.len() % 4 == 0)?;
                    let pad = s.len() - s.trim_end_matches('=').len();
                    check(
                        pad <= 2
                            && s.trim_end_matches('=')
                                .bytes()
                                .all(|b| b.is_ascii_alphanumeric() || b"+/".contains(&b)),
                    )?;
                    unsafe {
                        EVP_DecodeBlock(buf.as_mut_ptr(), s.as_ptr(), s.len() as i32) - pad as i32
                    }
                } else {
                    check(flags.is_empty())?;
                    unsafe { EVP_EncodeBlock(buf.as_mut_ptr(), data.as_ptr(), data.len() as i32) }
                };
                check(len >= 0)?;
                buf.truncate(len as usize);
                out = String::from_utf8(buf).map_err(|_| bad())?;
                if flags.is_empty() {
                    out.push('\n');
                }
            }
            _ => return Err(bad()),
        }
        limit(out.len())?;
        Ok(out)
    }
    fn eval(&mut self, text: &str) -> Result<String> {
        if let Some(answer) = self.resume(text)? {
            return Ok(answer);
        }
        self.session.wait = std::time::Duration::ZERO;
        self.session.record(text);
        let mut result = String::new();
        let mut stream = String::new();
        let mut ok = true;
        let mut run = true;
        for mut stage in parse(text)? {
            if run {
                self.session.expand(&mut stage.args)?;
                self.session.status = 0;
                let answer = (|| -> Result<String> {
                    if let Some(f) = stage.input {
                        stream = self.read(&f)?;
                    }
                    let args: Vec<_> = stage.args.iter().map(String::as_str).collect();
                    let data = self.execute(args[0], &args[1..], &stream)?;
                    if let Some((f, append)) = stage.output {
                        self.save(&f, append, &data)?;
                        return Ok(String::new());
                    }
                    Ok(data)
                })();
                if let Err(e) = &answer {
                    self.session.status = if e.kind() == io::ErrorKind::TimedOut {
                        124
                    } else {
                        1
                    };
                }
                ok = self.session.status == 0;
                stream = match answer {
                    Ok(s) => s,
                    Err(e) => {
                        if stage.next != "||" {
                            row(&mut result, &format!("{}: {e}", stage.args[0]))?;
                        }
                        String::new()
                    }
                };
            }
            if stage.next == "|" {
                run &= ok || !stream.is_empty();
                continue;
            }
            push(&mut result, &stream)?;
            stream.clear();
            run = match stage.next.as_str() {
                "&&" => ok,
                "||" => !ok,
                _ => true,
            };
        }
        Ok(result)
    }
}
pub(super) fn run(
    _root: &File,
    dir: &mut String,
    text: &str,
    ipc: &UnixDatagram,
    session: &mut Session,
) -> String {
    let mut shell = Shell {
        session,
        root: Path::new("/"),
        dir,
        ipc: Some(ipc),
    };
    let s = shell.eval(text).unwrap_or_else(|e| e.to_string());
    terminal(text, &s)
}
fn terminal(text: &str, s: &str) -> String {
    if matches!(text.trim(), "clear" | "reset") && s == "\n".repeat(32) {
        return "\x1b[2J\x1b[H".into();
    }
    s.trim_end_matches('\n')
        .chars()
        .filter(|c| !c.is_control() || matches!(c, '\n' | '\t'))
        .collect()
}
#[test]
fn private_ram_shell() {
    let tmp = std::env::temp_dir().join(format!("uke-serial-{}", std::process::id()));
    fs::create_dir(&tmp).unwrap();
    let (a, _b) = UnixDatagram::pair().unwrap();
    let mut sh = Shell {
        session: &mut Session::default(),
        root: &tmp,
        dir: &mut String::new(),
        ipc: Some(&a),
    };
    assert_eq!(sh.eval("seq 5 | avg").unwrap(), "3\n");
    assert_eq!(
        sh.eval("echo ab cd | awk '{print $2}' | upper").unwrap(),
        "CD\n"
    );
    assert!(sh.eval("ukerec help").unwrap().contains("wifi on"));
    assert_eq!(sh.eval("mkdir work && cd work && pwd").unwrap(), "/work\n");
    assert_eq!(sh.eval("printf '%s\\n' beta alpha beta > 'a b'; echo delta >> 'a b'; sort -u < 'a b' | head -n 2 | tr a-z A-Z").unwrap(),"ALPHA\nBETA\n");
    assert_eq!(
        sh.eval("cp 'a b' c; mv c d; grep -n beta d | cut -d: -f1")
            .unwrap(),
        "1\n3\n"
    );
    assert_eq!(sh.eval("cat 'a b' | uniq | wc -l").unwrap(), "4\n");
    assert_eq!(
        sh.eval("echo -n abc | base64 | base64 -d | sha256sum")
            .unwrap(),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  -\n"
    );
    assert_eq!(sh.eval("test -f missing || echo yes").unwrap(), "yes\n");
    assert_eq!(sh.eval("echo 'a|b;c' | sed 's/;/+/g'").unwrap(), "a|b+c\n");
    assert!(sh
        .eval("echo nope > ../../escape")
        .unwrap()
        .contains("echo:"));
    assert!(sh.eval("seq 9000000").unwrap().contains("limit"));
    for s in [
        "echo 'oops",
        "cat |",
        "echo >",
        ">x",
        "ls & whoami",
        "echo x > y > z",
    ] {
        assert!(parse(s).is_err());
    }
    fs::remove_dir_all(tmp).unwrap();
}

pub(crate) fn guest(args: &[String]) -> Result<()> {
    use std::io::BufRead;
    unsafe extern "C" {
        fn getuid() -> u32;
    }
    let root = Path::new("/home/recovery");
    check(
        unsafe { getuid() } == 1000
            && root.symlink_metadata()?.is_dir()
            && root.symlink_metadata()?.uid() == 1000
            && Path::new("/usr/bin/uke-guest-shell").is_file(),
    )?;
    let mut shell = Shell {
        root,
        session: &mut Session::default(),
        dir: &mut String::new(),
        ipc: None,
    };
    if let [flag, line] = args {
        check(flag == "-c")?;
        print!("{}", shell.eval(line)?);
        return Ok(());
    }
    check(args.is_empty())?;
    println!("Uke Recovery | temporary RAM shell | help");
    let mut input = io::stdin().lock();
    loop {
        print!("$ ");
        io::stdout().flush()?;
        let mut line = String::new();
        if input.by_ref().take(514).read_line(&mut line)? == 0 || line.trim() == "exit" {
            return Ok(());
        }
        check(line.len() <= 513)?;
        let s = shell
            .eval(line.trim_end())
            .unwrap_or_else(|e| e.to_string());
        println!("{}", terminal(&line, &s));
    }
}

#[cfg(test)]
mod extensions {
    use super::*;

    fn with_ram(name: &str, mut test: impl FnMut(&mut Shell<'_>)) {
        let root = std::env::temp_dir().join(format!("uke-{name}-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Cleanup(root.clone());
        let mut shell = Shell {
            root: &root,
            dir: &mut String::new(),
            session: &mut Session::default(),
            ipc: None,
        };
        test(&mut shell)
    }
    #[test]
    fn bounded_text_search_and_rename() {
        with_ram("extended", |sh| {
            fs::write(sh.root.join("dump"), b"abc\x80text\0hello\xff").unwrap();
            assert_eq!(sh.eval("strings dump").unwrap(), "text\nhello\n");
            assert_eq!(
                sh.eval("echo 'one two three' | fmt -w 8").unwrap(),
                "one two\nthree\n"
            );
            assert_eq!(
                sh.eval("echo hello > a; rename a b a; fd '^b$'").unwrap(),
                "/b\n"
            );
            assert_eq!(sh.eval("locate /b").unwrap(), "/b\n");
            assert_eq!(sh.eval("rg -i 'HE..O' b").unwrap(), "/b:hello\n");
            for dest in ["dump", "..", "/dev/disk", ""] {
                assert!(sh.execute("rename", &["b", dest, "b"], "").is_err());
            }
            assert_eq!(sh.eval("cat b").unwrap(), "hello\n");
            assert_eq!(sh.eval("whereis rg").unwrap(), "rg: Rust builtin\n");
        });
    }
    #[test]
    fn grep_context_and_limits() {
        with_ram("grep", |sh| {
            assert_eq!(
                sh.eval("mkdir logs; printf '0\\nErr4\\n2\\n3\\n4\\nwarn\\n' > logs/a")
                    .unwrap(),
                ""
            );
            assert_eq!(
                sh.eval("grep -rinE -C 1 'err[0-9]+|warn' logs").unwrap(),
                "/logs/a-1-0\n/logs/a:2:Err4\n/logs/a-3-2\n--\n/logs/a-5-4\n/logs/a:6:warn\n"
            );
            assert_eq!(
                sh.eval("echo 'İyi iyi İyilik' | grep -iwo iyi").unwrap(),
                "İyi\niyi\n"
            );
            assert_eq!(sh.eval("grep -Ec '^[0-9]$' logs/a").unwrap(), "4\n");
            assert_eq!(
                sh.eval("grep -c missing logs/a; echo $?").unwrap(),
                "0\n1\n"
            );
            assert_eq!(
                sh.eval("grep -Eoq 'Err|warn' logs/a && echo found")
                    .unwrap(),
                "found\n"
            );
            assert!(sh.execute("grep", &["-E", "[abc"], "x").is_err());
            assert!(sh
                .execute("grep", &["-E", &"x".repeat(512)], &"x".repeat(LIMIT))
                .is_err());
            assert!(sh
                .execute("grep", &["-C", "18446744073709551615", "."], "x")
                .is_err());
        });
    }
    #[test]
    fn filters_and_restricted_tools() {
        with_ram("filters", |sh| {
            assert_eq!(
                sh.eval("printf 'a:3\\nb:8\\n' | awk -F: '$2 >= 4 {print NR,$1,$2*2+1,NF}'")
                    .unwrap(),
                "2 b 17 2\n"
            );
            assert_eq!(
                sh.eval("seq 6 | awk 'NR%2 == 0 {print $NF}'").unwrap(),
                "2\n4\n6\n"
            );
            assert_eq!(
                sh.eval("seq 6 | sed -n '3,5p' | sed '/4/d'").unwrap(),
                "3\n5\n"
            );
            assert_eq!(
                sh.eval("echo 'A1 B22' | sed -E 's#[0-9]+#[&]#g'").unwrap(),
                "A[1] B[22]\n"
            );
            assert_eq!(
                sh.eval("seq 4 | xargs -n 2 echo hello").unwrap(),
                "hello 1 2\nhello 3 4\n"
            );
            assert!(sh.execute("xargs", &["reboot"], "fastboot").is_err());
            assert!(sh.execute("awk", &["{system($0)}"], "any").is_err());
            assert!(sh.execute("awk", &["{print $1/0}"], "1").is_err());
            assert_eq!(
                sh.eval("seq 5 | split -l 2 - part; cat partab").unwrap(),
                "3\n4\n"
            );
            assert!(sh
                .execute("split", &["-l", "1"], &"x\n".repeat(129))
                .is_err());
            assert_eq!(
                sh.eval("seq 20 | shuf -n 5 | sort -u | wc -l").unwrap(),
                "5\n"
            );
            assert_eq!(
                sh.eval("seq 3 > a; seq 2 4 > b; comm -12 a b").unwrap(),
                "2\n3\n"
            );
            assert_eq!(
                sh.eval("diff -u a b").unwrap(),
                "--- a\n+++ b\n@@ -1,3 +1,3 @@\n-1\n-2\n-3\n+2\n+3\n+4\n"
            );
        });
    }
    #[test]
    fn json_selectors() {
        with_ram("json", |sh| {
            let data = r#"{"a": [ {"text":"im\u0067"}, {"text":"\ud83d\udc4b"} ] }"#;
            assert_eq!(
                sh.execute("jq", &["-r", ".a[].text"], data).unwrap(),
                "img\n👋\n"
            );
            assert_eq!(
                sh.execute("jq", &[".a[0]"], data).unwrap(),
                "{\"text\":\"im\\u0067\"}\n"
            );
            assert_eq!(sh.execute("jq", &[".a | length"], data).unwrap(), "2\n");
            assert_eq!(sh.execute("jq", &[".missing"], data).unwrap(), "null\n");
            for bad in ["01", "null true", "[1,]", "\"\\ud800\"", "{\"a\":+4}", "1."] {
                assert!(sh.execute("jq", &["."], bad).is_err(), "{bad}")
            }
            assert!(sh.execute("jq", &["."], &"[".repeat(1000)).is_err());
        });
    }
    #[test]
    fn ram_files_only() {
        with_ram("tree", |sh| {
            assert_eq!(
                sh.eval(
                    "mkdir -p work/sub; echo 123 > work/a.txt; touch work/sub/b.txt; touch .hidden"
                )
                .unwrap(),
                ""
            );
            assert_eq!(
                sh.eval("find work -type f -size +2c -name '*.txt'")
                    .unwrap(),
                "/work/a.txt\n"
            );
            assert_eq!(
                sh.eval("tree -L 1 work").unwrap(),
                "/work/\n/work/a.txt\n/work/sub/\n"
            );
            assert_eq!(sh.eval("du -sh *").unwrap(), "4\t/work\n");
            assert!(sh.eval("ls -lah").unwrap().contains(".hidden"));
            assert!(sh.eval("df -h").unwrap().contains("Available"));
            assert_eq!(
                sh.eval("chmod 600 work/a.txt; truncate -s 2 work/a.txt; cat work/a.txt")
                    .unwrap(),
                "12"
            );
            assert!(sh.execute("chmod", &["4755", "work/a.txt"], "").is_err());
            assert!(sh
                .execute("truncate", &["-s", "65537", "work/a.txt"], "")
                .is_err());
            let mk = sh.eval("mktemp -d").unwrap();
            assert!(sh.path(mk.trim()).unwrap().is_dir());
            std::os::unix::fs::symlink("work", sh.root.join("link")).unwrap();
            assert!(sh.read("link/a.txt").is_err());
            assert!(sh.save("link/missing", false, "x").is_err());
            assert!(sh.execute("cp", &["work/a.txt", "link"], "").is_err());
            assert!(sh.execute("find", &["."], "").is_err());
            fs::hard_link(sh.root.join("work/a.txt"), sh.root.join("alias")).unwrap();
            assert!(sh.save("alias", false, "x").is_err());
        });
    }
    #[test]
    fn interactive_session() {
        with_ram("editor", |sh| {
            assert_eq!(sh.eval("alias ll='ls -la'; touch .a").unwrap(), "");
            assert!(sh.eval("ll").unwrap().contains(".a"));
            assert!(sh.execute("alias", &["dark=reboot"], "").is_err());
            assert_eq!(sh.eval("unalias ll; ll || echo $?").unwrap(), "1\n");
            assert_eq!(sh.eval("echo '$?'").unwrap(), "$?\n");
            assert_eq!(
                sh.eval("timeout 0.001 sleep 1 || echo $?").unwrap(),
                "124\n"
            );
            assert!(sh.execute("timeout", &["1", "rm", ".a"], "").is_err());
            assert!(sh.eval("time echo ok").unwrap().starts_with("ok\nreal "));
            sh.eval("pwd").unwrap();
            sh.eval("echo private").unwrap();
            let history = sh.eval("history").unwrap();
            assert!(history.contains("pwd") && !history.contains("private"));
            assert_eq!(sh.eval("history -c; history").unwrap(), "");
            assert!(sh.eval("seq 5 | less -n 2").unwrap().starts_with("1\n2\n"));
            assert!(sh.eval("n").unwrap().starts_with("3\n4\n"));
            assert!(sh.eval("b").unwrap().starts_with("1\n2\n"));
            sh.eval("q").unwrap();
            sh.eval("nano foo").unwrap();
            sh.eval("i 1 first").unwrap();
            sh.eval("s 1 second").unwrap();
            assert!(sh.eval("q").unwrap().contains("unsaved"));
            assert_eq!(sh.eval("w").unwrap(), "saved\n");
            sh.eval("q").unwrap();
            assert_eq!(sh.eval("cat foo").unwrap(), "second\n");
        });
    }
    #[test]
    fn binary_integrity_and_archives() {
        with_ram("archive", |sh| {
            assert_eq!(
                sh.eval("echo -n abc > input; sha256sum input > sums; sha256sum -c sums")
                    .unwrap(),
                "input: OK\n"
            );
            assert!(sh
                .eval("sha512sum input")
                .unwrap()
                .starts_with("ddaf35a193617aba"));
            assert!(sh
                .eval("b2sum input")
                .unwrap()
                .starts_with("ba80a53f981c4d0d"));
            assert!(sh.eval("hexdump -C input").unwrap().contains("|abc|"));
            assert_eq!(
                sh.eval("gzip input; rm input; gunzip input.gz; cat input")
                    .unwrap(),
                "abc"
            );
            assert_eq!(
                sh.eval("tar -czf bundle.tgz input sums; tar -tf bundle.tgz")
                    .unwrap(),
                "input\nsums\n"
            );
            assert!(sh.execute("tar", &["-xf", "bundle.tgz"], "").is_err());
            assert_eq!(
                sh.eval("rm input sums; tar -xf bundle.tgz; sha256sum -c sums")
                    .unwrap(),
                "input: OK\n"
            );
            assert_eq!(
                sh.eval("echo changed > input; sha256sum -c sums").unwrap(),
                "sha256sum: input: FAILED\n"
            );
            assert!(sh
                .execute("tar", &["-cf", "unsafe.tar", "../input"], "")
                .is_err());
        })
    }
}

// SPDX-License-Identifier: MIT
use super::*;
use std::{
    collections::BTreeMap,
    time::{Duration, Instant},
};
#[derive(Default)]
pub struct Session {
    pub(super) status: u8,
    pub(super) wait: Duration,
    pub(super) reports: Option<std::os::unix::net::UnixStream>,
    history: Vec<String>,
    aliases: BTreeMap<String, Vec<String>>,
    pager: Option<Pager>,
    buffer: Option<Buffer>,
}
struct Pager {
    lines: Vec<String>,
    offset: usize,
    count: usize,
}
impl Pager {
    fn show(&self) -> Result<String> {
        let mut out = String::new();
        for line in self.lines.iter().skip(self.offset).take(self.count) {
            row(&mut out, line)?
        }
        if self.lines.len() > self.count {
            row(
                &mut out,
                &format!(
                    "-- {}/{}  n next  b back  /text search  q quit --",
                    (self.offset + self.count).min(self.lines.len()),
                    self.lines.len()
                ),
            )?
        }
        Ok(out)
    }
}
struct Buffer {
    path: String,
    lines: Vec<String>,
    dirty: bool,
}
impl Buffer {
    fn show(&self, from: usize) -> Result<String> {
        let mut out = format!(
            "nano {}{} | i N text | s N text | d N | p N | w save | q quit | q! discard\n",
            self.path,
            if self.dirty { " *" } else { "" }
        );
        for (i, line) in self.lines.iter().enumerate().skip(from).take(16) {
            row(&mut out, &format!("{}  {}", i + 1, line))?
        }
        Ok(out)
    }
}
impl Session {
    pub(super) fn interactive(&self) -> bool {
        self.pager.is_some() || self.buffer.is_some()
    }
    pub(super) fn record(&mut self, s: &str) {
        if crate::client::remember(s) && self.history.last().is_none_or(|last| last != s) {
            if self.history.len() == 16 {
                self.history.remove(0);
            }
            self.history.push(s.into())
        }
    }
    pub(super) fn expand(&self, words: &mut Vec<String>) -> Result<()> {
        if let Some(alias) = self.aliases.get(&words[0]) {
            words.splice(..1, alias.iter().cloned());
        }
        let status = self.status.to_string();
        for arg in words.iter_mut() {
            if arg.contains('\x01') {
                *arg = arg.replace('\x01', &status)
            }
        }
        check(words.iter().map(|s| s.len() + 1).sum::<usize>() <= 1024)
    }
}
// Wrappers and alias expansions can never select privileged control requests,
// session mutation, file writes, another wrapper or an external executable.
pub(super) fn read_only(cmd: &str) -> bool {
    matches!(
        cmd,
        "echo"
            | "basename"
            | "dirname"
            | "realpath"
            | "cat"
            | "ls"
            | "stat"
            | "file"
            | "readlink"
            | "wc"
            | "head"
            | "tail"
            | "grep"
            | "sed"
            | "awk"
            | "sort"
            | "uniq"
            | "tr"
            | "cut"
            | "jq"
            | "df"
            | "du"
            | "tree"
            | "find"
            | "sha256sum"
            | "base64"
            | "pwd"
            | "id"
            | "seq"
            | "upper"
            | "lower"
            | "true"
            | "false"
    )
}
thread_local! {
    static DEADLINE: std::cell::Cell<Option<Instant>> = const {std::cell::Cell::new(None)};
}
pub(super) fn tick() -> Result<()> {
    if DEADLINE.get().is_some_and(|d| Instant::now() >= d) {
        Err(io::ErrorKind::TimedOut.into())
    } else {
        Ok(())
    }
}
fn seconds(s: &str) -> Result<Duration> {
    let n = s
        .strip_suffix('s')
        .unwrap_or(s)
        .parse::<f64>()
        .map_err(|_| bad())?;
    check((0.0..=5.0).contains(&n))?;
    Ok(Duration::from_secs_f64(n))
}
impl Shell<'_> {
    fn sleep(&mut self, amount: Duration) -> Result<()> {
        self.session.wait = self.session.wait.checked_add(amount).ok_or_else(bad)?;
        check(self.session.wait <= Duration::from_secs(5))?;
        std::thread::sleep(amount);
        Ok(())
    }
    pub(super) fn resume(&mut self, text: &str) -> Result<Option<String>> {
        check(text.len() <= 512)?;
        if let Some(mut page) = self.session.pager.take() {
            match text {
                "q" => return Ok(Some(String::new())),
                "n" | " " => {
                    if page.offset + page.count < page.lines.len() {
                        page.offset += page.count
                    }
                }
                "b" => page.offset = page.offset.saturating_sub(page.count),
                "g" => page.offset = 0,
                "G" => page.offset = page.lines.len().saturating_sub(page.count),
                _ if text.starts_with('/') => {
                    if let Some(index) = page
                        .lines
                        .iter()
                        .skip(page.offset + 1)
                        .position(|s| s.contains(&text[1..]))
                    {
                        page.offset += index + 1;
                    } else {
                        self.session.pager = Some(page);
                        return Ok(Some("no match\n".into()));
                    }
                }
                _ => return Ok(None),
            }
            let out = page.show()?;
            self.session.pager = Some(page);
            return Ok(Some(out));
        }
        if self.session.buffer.is_none() {
            return Ok(None);
        }
        // An attached PC companion always probes the version first. Do not
        // interpret companion frames as edits or exit a dirty session.
        if text == "ukerec version" {
            return Ok(Some("nano active, finish editing first\n".into()));
        }
        let mut buf = self.session.buffer.take().ok_or_else(bad)?;
        if text == "q!" || (text == "q" && !buf.dirty) {
            return Ok(Some(String::new()));
        }
        let answer = (|| {
            match text {
                "q" => return Ok("unsaved changes, w to save or q! to discard\n".into()),
                "w" => {
                    self.save(&buf.path, false, &buf.lines.concat())?;
                    buf.dirty = false;
                    return Ok("saved\n".into());
                }
                "p" => return buf.show(0),
                _ => (),
            }
            let mut args = text.splitn(3, ' ');
            let op = args.next().ok_or_else(bad)?;
            let n = number(args.next().ok_or_else(bad)?)?
                .checked_sub(1)
                .ok_or_else(bad)?;
            let rest = args.next();
            match op {
                "p" if rest.is_none() => return buf.show(n),
                "d" if rest.is_none() && n < buf.lines.len() => {
                    buf.lines.remove(n);
                }
                "s" | "i" if n < buf.lines.len() || (op == "i" && n == buf.lines.len()) => {
                    let line = rest.unwrap_or("").to_owned() + "\n";
                    let old = if op == "s" { buf.lines[n].len() } else { 0 };
                    let extra = usize::from(
                        n == buf.lines.len()
                            && buf.lines.last().is_some_and(|s| !s.ends_with('\n')),
                    );
                    limit(
                        buf.lines.iter().map(String::len).sum::<usize>() - old + line.len() + extra,
                    )?;
                    if extra == 1 {
                        buf.lines[n - 1].push('\n')
                    }
                    if op == "s" {
                        buf.lines[n] = line
                    } else {
                        buf.lines.insert(n, line)
                    }
                }
                _ => return Err(bad()),
            }
            buf.dirty = true;
            buf.show(n.saturating_sub(4))
        })();
        self.session.buffer = Some(buf);
        answer.map(Some)
    }
    pub(super) fn interactive(
        &mut self,
        cmd: &str,
        mut args: &[&str],
        stdin: &str,
    ) -> Result<String> {
        let mut out = String::new();
        match cmd {
            "nano" => {
                let [name] = args else { return Err(bad()) };
                let path = self.name(&self.path(name)?)?;
                let text = match self.read(name) {
                    Ok(s) => s,
                    Err(e) if e.kind() == io::ErrorKind::NotFound => String::new(),
                    Err(e) => return Err(e),
                };
                check(
                    !text
                        .chars()
                        .any(|c| c.is_control() && !matches!(c, '\n' | '\t' | '\r')),
                )?;
                let buf = Buffer {
                    path,
                    lines: text.split_inclusive('\n').map(str::to_owned).collect(),
                    dirty: false,
                };
                out = buf.show(0)?;
                self.session.buffer = Some(buf);
            }
            "less" | "more" => {
                let mut count = 20;
                if let ["-n", n, rest @ ..] = args {
                    args = rest;
                    count = number(n)?
                }
                check((1..=200).contains(&count))?;
                let lines = self
                    .source(args, stdin)?
                    .lines()
                    .map(str::to_owned)
                    .collect();
                let page = Pager {
                    lines,
                    offset: 0,
                    count,
                };
                out = page.show()?;
                if page.lines.len() > count {
                    self.session.pager = Some(page)
                }
            }
            "history" => {
                check(matches!(args, [] | ["-c"]))?;
                if args == ["-c"] {
                    self.session.history.clear()
                }
                for (i, line) in self.session.history.iter().enumerate() {
                    row(&mut out, &format!("{} {line}", i + 1))?
                }
            }
            "alias" if args.is_empty() => {
                for (name, words) in &self.session.aliases {
                    row(&mut out, &format!("{name}='{}'", words.join(" ")))?
                }
            }
            "alias" => {
                let [value] = args else { return Err(bad()) };
                let (name, expansion) = value.split_once('=').ok_or_else(bad)?;
                check(
                    !name.is_empty()
                        && name.len() <= 32
                        && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'),
                )?;
                check(
                    !HELP.split_whitespace().any(|v| v == name)
                        && !matches!(name, "exit" | "ukerec" | "reboot"),
                )?;
                let words: Vec<_> = expansion.split_whitespace().map(str::to_owned).collect();
                check(words.first().is_some_and(|s| read_only(s)))?;
                check(words[1..].iter().all(|word| {
                    word.starts_with('-')
                        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                }))?;
                check(self.session.aliases.len() < 32 || self.session.aliases.contains_key(name))?;
                self.session.aliases.insert(name.to_owned(), words);
            }
            "unalias" => {
                let [name] = args else { return Err(bad()) };
                check(self.session.aliases.remove(*name).is_some())?
            }
            "apropos" => {
                let [term] = args else { return Err(bad()) };
                let key = term.to_lowercase();
                for line in HELP
                    .lines()
                    .filter(|line| line.to_lowercase().contains(&key))
                {
                    row(&mut out, line)?
                }
            }
            "xargs" => {
                let mut n = 64;
                if let ["-n", v, rest @ ..] = args {
                    args = rest;
                    n = number(v)?
                }
                check((1..=64).contains(&n))?;
                let (&tool, fixed) = args.split_first().unwrap_or((&"echo", &[]));
                check(matches!(
                    tool,
                    "echo"
                        | "basename"
                        | "dirname"
                        | "stat"
                        | "wc"
                        | "sha256sum"
                        | "file"
                        | "cat"
                        | "realpath"
                        | "readlink"
                ))?;
                let words: Vec<_> = stdin.split_whitespace().take(257).collect();
                check(words.len() <= 256 && words.len().div_ceil(n) <= 64)?;
                for batch in words.chunks(n) {
                    let mut all = fixed.to_vec();
                    check(batch.iter().all(|s| !s.starts_with('-')))?;
                    all.extend_from_slice(batch);
                    check(all.iter().map(|s| s.len() + 1).sum::<usize>() <= 1024)?;
                    push(&mut out, &self.execute(tool, &all, "")?)?;
                }
            }
            "sleep" => {
                let [s] = args else { return Err(bad()) };
                self.sleep(seconds(s)?)?;
            }
            "time" | "timeout" => {
                let timeout = if cmd == "timeout" {
                    let (&s, rest) = args.split_first().ok_or_else(bad)?;
                    args = rest;
                    let t = seconds(s)?;
                    check(!t.is_zero())?;
                    Some(t)
                } else {
                    None
                };
                let (&tool, params) = args.split_first().ok_or_else(bad)?;
                check(read_only(tool) || tool == "sleep")?;
                let start = Instant::now();
                if let ("sleep", [s], Some(t)) = (tool, params, timeout) {
                    self.sleep(seconds(s)?.min(t))?;
                } else {
                    DEADLINE.set(timeout.map(|t| start + t));
                    let result = self.execute(tool, params, stdin);
                    DEADLINE.set(None);
                    out = result?;
                }
                let elapsed = start.elapsed();
                if timeout.is_some_and(|t| elapsed >= t) {
                    return Err(io::ErrorKind::TimedOut.into());
                }
                if cmd == "time" {
                    row(&mut out, &format!("real {:.6}s", elapsed.as_secs_f64()))?
                }
            }
            _ => return Err(bad()),
        }
        Ok(out)
    }
}

// SPDX-License-Identifier: MIT
// The only caller runs in a fresh nodev,nosuid,noexec tmpfs chroot after
// dropping all groups and privileges. No external program or symlink creation.
use super::diag;
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::{fs::MetadataExt, net::UnixDatagram},
    path::{Path, PathBuf},
};
type Result<T> = io::Result<T>;
const LIMIT: usize = 65536;
const HELP: &str = "Uke Recovery Rust shell | 32 MiB private RAM | exit clears files
pwd cd ls [-la] mkdir [-p] rmdir touch stat cp mv rm cat write append tee [-a]
echo [-n] printf (%s, \\n, \\t) seq true false basename dirname realpath test
head tail [-n N] wc [-lwc] grep [-invF] cut -dX -fN sort [-urn] uniq [-c]
tr FROM TO | sed s/old/new/g | rev tac nl join
diff cmp sha256sum base64 [-d] hex strings od du df find tree date +%s id whoami
diag wifi power cpu usb log ps uname uptime free lsmod lsblk ip link sensors lsusb
ssh-key ssh-ed25519 PUBLIC_BLOB   (confirm fingerprint on tablet)
reboot [check] [system|linux|android|A|B|recovery|fastboot|bootloader|rescue|poweroff]
help ukerec | which type clear reset who groups hostname arch nproc uname -a
column expand xxd awk '{print $1}' fold -w N paste basename dirname
upper lower trim sum min max avg count dos2unix comm file readlink
display input routes sockets interrupts pressure vmstat diskstats cpufreq battery loadavg
ukerec help | mfetch | jobs | services | rotation | network | memory | mounts | thermal | storage
Quotes, escapes, | < > >> ; && ||. UTF-8. 512-byte commands. 64 KiB per stage.";
fn bad() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidInput,
        "invalid arguments or syntax (help)",
    )
}
fn check(b: bool) -> Result<()> {
    if b {
        Ok(())
    } else {
        Err(bad())
    }
}
fn limit(n: usize) -> Result<()> {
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
        Ok(self.root.join(p))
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
        if let Some(code) = diag::command(cmd) {
            check(a.is_empty() || matches!((cmd, a), ("ip", ["link"]) | ("uname", ["-a"])))?;
            return Ok(match self.ipc {Some(sock)=>diag::query(sock,code)?,None=>diag::report(code).ok_or_else(bad)?} + "\n");
        }
        match cmd {
            "reboot" => {
                let mut args=vec!["reboot"];
                args.extend_from_slice(a);
                row(&mut out,&crate::control::request(&args)?)?
            }
            "ukerec" => row(&mut out, &crate::control::request(a)?)?,
            "jobs" => row(&mut out,&crate::control::request(&["ps"])?)?,
            "help" if a==["ukerec"]=>row(&mut out,crate::control::HELP)?,
            "help" if !a.is_empty() => {
                let entry=HELP.lines().find(|line|line.split_whitespace().any(|word|Some(&word)==a.first())).ok_or_else(bad)?;
                row(&mut out,entry)?;
            }
            "help" => row(&mut out, HELP)?,
            "type"|"which" => for name in a {
                check(diag::command(name).is_some() || HELP.split_whitespace().any(|w|w==*name))?;
                row(&mut out,&format!("{name}: Rust builtin"))?;
            }
            "clear"|"reset"=>out.push_str(&"\n".repeat(32)),
            "arch"=>row(&mut out,std::env::consts::ARCH)?,
            "hostname"=>row(&mut out,"uke-recovery")?,
            "nproc"=>row(&mut out,&std::thread::available_parallelism()?.get().to_string())?,
            "groups"|"who"=> {
                unsafe extern "C"{fn getuid()->u32; fn getgid()->u32;}
                row(&mut out,&unsafe{if cmd=="who"{getuid()}else{getgid()}}.to_string())?;
            }
            "file"|"readlink"=>for name in a{
                let path=self.path(name)?;
                let m=fs::symlink_metadata(&path)?;
                if cmd=="readlink"{
                    check(m.file_type().is_symlink())?;
                    row(&mut out,&fs::read_link(path)?.to_string_lossy())?;
                }else{
                    let kind=if m.is_dir(){"directory"}else if m.len()==0{"empty"}else if self.read(name).is_ok(){"UTF-8 text"}else{"data"};
                    row(&mut out,&format!("{name}: {kind}"))?;
                }
            }
            "paste"|"comm"=>{
                check(a.len()==2)?;
                let (x,y)=(self.read(a[0])?,self.read(a[1])?);
                if cmd=="paste"{
                    let mut left=x.lines(); let mut right=y.lines();
                    loop{
                        let (l,r)=(left.next(),right.next());
                        if l.is_none()&&r.is_none(){break}
                        row(&mut out,&format!("{}\t{}",l.unwrap_or(""),r.unwrap_or("")))?;
                    }
                }else{
                    let mut left=x.lines().peekable(); let mut right=y.lines().peekable();
                    while left.peek().is_some()||right.peek().is_some(){
                        match (left.peek(),right.peek()){
                            (Some(l),Some(r)) if l==r=>{row(&mut out,&format!("\t\t{}",left.next().unwrap()))?;right.next();},
                            (None,Some(_))=>row(&mut out,&format!("\t{}",right.next().unwrap()))?,
                            (Some(l),Some(r)) if l>r=> row(&mut out,&format!("\t{}",right.next().unwrap()))?,
                            _=>row(&mut out,left.next().unwrap())?
                        }
                    }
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
                self.ipc.ok_or_else(bad)?.send(format!("K{line}").as_bytes())?;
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
            "cp" | "mv" | "cmp" | "diff" => {
                check(a.len() == 2)?;
                if matches!(cmd, "cp" | "mv") {
                    let src = self.path(a[0])?;
                    let mut dst = self.path(a[1])?;
                    if dst.is_dir() {
                        dst.push(src.file_name().ok_or_else(bad)?)
                    }
                    check(src != dst && src.is_file())?;
                    if cmd == "cp" {
                        fs::copy(src, dst)?;
                    } else {
                        fs::rename(src, dst)?;
                    }
                } else {
                    let x = self.read(a[0])?;
                    let y = self.read(a[1])?;
                    if x != y {
                        if cmd == "cmp" {
                            return Err(io::Error::other("files differ"));
                        }
                        row(&mut out, "--- first")?;
                        push(&mut out, &x)?;
                        row(&mut out, "\n+++ second")?;
                        push(&mut out, &y)?;
                    }
                }
            }
            "find" | "du" | "tree" | "ls" | "stat" => {
                let mut flags = "";
                if cmd == "ls" && a.first().is_some_and(|s| s.starts_with('-')) {
                    flags = a[0];
                    check(flags.chars().all(|c| "-la1h".contains(c)))?;
                    a = &a[1..];
                }
                check(a.len() <= 1)?;
                let base = self.path(a.first().unwrap_or(&"."))?;
                let mut stack = vec![base.clone()];
                let mut total = 0;
                while let Some(p) = stack.pop() {
                    let m = p.metadata()?;
                    if m.is_file() {
                        total += m.len();
                    }
                    if m.is_dir() && cmd != "stat" && (cmd != "ls" || p == base) {
                        let mut children = fs::read_dir(&p)?
                            .map(|e| e.map(|d| d.path()))
                            .collect::<Result<Vec<_>>>()?;
                        children.sort();
                        stack.extend(children.into_iter().rev());
                        if cmd == "ls" {
                            continue;
                        }
                    }
                    if cmd == "du" {
                        continue;
                    }
                    let mut name = self.name(&p)?;
                    if cmd == "ls" {
                        name = p
                            .file_name()
                            .ok_or_else(bad)?
                            .to_string_lossy()
                            .into_owned();
                        if name.starts_with('.') && !flags.contains('a') {
                            continue;
                        }
                    }
                    if m.is_dir() && name != "/" {
                        name.push('/')
                    }
                    if cmd == "stat" || flags.contains('l') {
                        push(
                            &mut out,
                            &format!(
                                "{:04o} {} {} {:8} ",
                                m.mode() & 0o7777,
                                m.uid(),
                                m.gid(),
                                m.len()
                            ),
                        )?;
                    }
                    row(&mut out, &name)?;
                }
                if cmd == "du" {
                    row(&mut out, &format!("{total} bytes"))?;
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
        if matches!(
            cmd,
            "sort" | "wc" | "uniq" | "grep" | "base64" | "head" | "tail"
        ) && a.first().is_some_and(|s| s.starts_with('-') && s.len() > 1)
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
            "awk" | "grep" | "sed" => (arg()?, ""),
            "fold"=>{check(arg()?=="-w")?; n=number(arg()?)?;check((1..=4096).contains(&n))?;("","")},
            "upper"|"lower"|"trim"|"sum"|"min"|"max"|"avg"|"count"|"dos2unix"|"xxd"|"column"|"expand"=>("",""),
            "tr" | "cut" => (arg()?, arg()?),
            "cat" | "sort" | "uniq" | "wc" | "rev" | "tac" | "nl" | "join" | "hex" | "od"
            | "base64" | "strings" | "sha256sum" => ("", ""),
            _ => return Err(io::Error::other("unknown command (help)")),
        };
        let data = self.source(a, stdin)?;
        let lines = || data.lines();
        match cmd {
            "cat" => out = data,
            "upper"=>out=data.to_uppercase(),
            "lower"=>out=data.to_lowercase(),
            "count"=>row(&mut out,&data.lines().count().to_string())?,
            "trim"=>for l in data.lines(){row(&mut out,l.trim())?},
            "expand"=>out=data.replace('\t',"        "),
            "dos2unix"=>out=data.replace("\r\n","\n"),
            "column"=>for line in data.lines(){row(&mut out,&line.split_whitespace().collect::<Vec<_>>().join("\t"))?;},
            "fold"=>for line in data.lines(){for part in line.chars().collect::<Vec<_>>().chunks(n){row(&mut out,&part.iter().collect::<String>())?;}},
            "awk"=>{
                let field=p.strip_prefix("{print $").and_then(|s|s.strip_suffix('}')).ok_or_else(bad)?;
                let idx=number(field)?;
                for l in data.lines(){row(&mut out,if idx==0{l}else{l.split_whitespace().nth(idx-1).unwrap_or("")})?;}
            },
            "sum"|"min"|"max"|"avg"=>{
                let mut value=0f64;let mut num=0;
                for v in data.split_whitespace(){
                    let x=v.parse::<f64>().map_err(|_|bad())?;
                    check(x.is_finite())?;
                    value=match cmd{"min" if num>0=>value.min(x),"max" if num>0=>value.max(x),"min"|"max"=>x,_=>value+x};
                    num+=1;
                }
                check(num>0&&value.is_finite())?;
                if cmd=="avg"{value/=num as f64;}
                row(&mut out,&value.to_string())?;
            },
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
            "grep" => {
                check(flags.chars().all(|c| "invF".contains(c)))?;
                for (i, s) in lines().enumerate() {
                    let matched = if flags.contains('i') {
                        s.to_lowercase().contains(&p.to_lowercase())
                    } else {
                        s.contains(p)
                    };
                    if matched != flags.contains('v') {
                        if flags.contains('n') {
                            push(&mut out, &format!("{}:", i + 1))?;
                        }
                        row(&mut out, s)?;
                    }
                }
                if out.is_empty() {
                    return Err(io::Error::other("no match"));
                }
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
            "sed" => {
                let fields: Vec<_> = p.split('/').collect();
                let ["s", from, to, mode] = fields[..] else {
                    return Err(bad());
                };
                check(!from.is_empty() && matches!(mode, "" | "g"))?;
                for s in lines() {
                    let mut left = s;
                    while let Some((l, r)) = left.split_once(from) {
                        push(&mut out, l)?;
                        push(&mut out, to)?;
                        left = r;
                        if mode == "" {
                            break;
                        }
                    }
                    row(&mut out, left)?;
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
            "strings" => {
                for s in data.split(char::is_control).filter(|x| x.len() >= 4) {
                    row(&mut out, s)?
                }
            }
            "xxd" | "hex" | "od" => {
                for chunk in data.as_bytes().chunks(16) {
                    for c in chunk {
                        push(&mut out, &format!("{c:02x} "))?;
                    }
                    push(&mut out, "\n")?;
                }
            }
            "sha256sum" => {
                check(a.len() <= 1)?;
                unsafe extern "C" {
                    fn SHA256(data: *const u8, n: usize, out: *mut u8) -> *mut u8;
                }
                let mut digest = [0; 32];
                check(
                    !unsafe { SHA256(data.as_ptr(), data.len(), digest.as_mut_ptr()) }.is_null(),
                )?;
                for c in digest {
                    out.push_str(&format!("{c:02x}"));
                }
                row(&mut out, &format!("  {}", a.first().unwrap_or(&"-")))?;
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
        let mut result = String::new();
        let mut stream = String::new();
        let mut ok = true;
        let mut run = true;
        for stage in parse(text)? {
            if run {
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
                ok = answer.is_ok();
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
                run &= ok;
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
pub(super) fn run(_root: &File, dir: &mut String, text: &str, ipc: &UnixDatagram) -> String {
    let mut shell = Shell {
        root: Path::new("/"),
        dir,
        ipc:Some(ipc),
    };
    let s = shell.eval(text).unwrap_or_else(|e| e.to_string());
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
        root: &tmp,
        dir: &mut String::new(),
        ipc: Some(&a),
    };
    assert_eq!(sh.eval("seq 5 | avg").unwrap(),"3\n");
    assert_eq!(sh.eval("echo ab cd | awk '{print $2}' | upper").unwrap(),"CD\n");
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

pub(crate) fn guest(args:&[String])->Result<()>{
    use std::io::BufRead;
    unsafe extern "C"{fn getuid()->u32;}
    let root=Path::new("/home/recovery");
    check(unsafe{getuid()}==1000&&root.symlink_metadata()?.uid()==1000&&Path::new("/usr/bin/uke-guest-shell").is_file())?;
    let mut shell=Shell{root,dir:&mut String::new(),ipc:None};
    if let [flag,line]=args{
        check(flag=="-c")?;
        print!("{}",shell.eval(line)?);
        return Ok(())
    }
    check(args.is_empty())?;
    println!("Uke Recovery | temporary RAM shell | help");
    let mut input=io::stdin().lock();
    loop{
        print!("$ ");io::stdout().flush()?;
        let mut line=String::new();
        if input.by_ref().take(514).read_line(&mut line)?==0 || line.trim()=="exit"{return Ok(())}
        check(line.len()<=513)?;
        println!("{}",shell.eval(line.trim_end()).unwrap_or_else(|e|e.to_string()).trim_end_matches('\n'));
    }
}

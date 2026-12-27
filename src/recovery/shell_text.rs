// SPDX-License-Identifier: MIT
use super::{pattern::Pattern, *};
#[path = "shell_awk.rs"]
mod awk;
#[path = "shell_json.rs"]
pub(crate) mod json;
fn take<'a>(args: &mut &[&'a str]) -> Result<&'a str> {
    let (&value, rest) = args.split_first().ok_or_else(bad)?;
    *args = rest;
    Ok(value)
}
impl Shell<'_> {
    pub(super) fn text(&mut self, cmd: &str, mut args: &[&str], stdin: &str) -> Result<String> {
        let mut out = String::new();
        match cmd {
            "grep" => return self.grep(args, stdin),
            "sed" => {
                let flags = files::flags(&mut args, "En")?;
                let expr = take(&mut args)?;
                return sed(expr, &flags, &self.source(args, stdin)?);
            }
            "awk" => {
                let mut sep = None;
                if let Some(delim) = args.first().and_then(|s| s.strip_prefix("-F")) {
                    args = &args[1..];
                    sep = Some(if delim.is_empty() {
                        take(&mut args)?
                    } else {
                        delim
                    });
                }
                let expr = take(&mut args)?;
                return awk::run(expr, sep, &self.source(args, stdin)?);
            }
            "jq" => {
                let flags = files::flags(&mut args, "rc")?;
                let expr = take(&mut args)?;
                return json::run(expr, flags.contains('r'), &self.source(args, stdin)?);
            }
            "split" => {
                let count = if args.first() == Some(&"-l") {
                    args = &args[1..];
                    number(take(&mut args)?)?
                } else {
                    1000
                };
                check(count > 0 && args.len() <= 2)?;
                let data = self.source(&args[..args.len().min(1)], stdin)?;
                let prefix = args.get(1).unwrap_or(&"x");
                let lines = data.split_inclusive('\n').collect::<Vec<_>>();
                check(lines.len().div_ceil(count) <= 128)?;
                let mut parts = Vec::new();
                for (i, chunk) in lines.chunks(count).enumerate() {
                    let name = format!(
                        "{prefix}{}{}",
                        (b'a' + (i / 26) as u8) as char,
                        (b'a' + (i % 26) as u8) as char
                    );
                    let path = self.path(&name)?;
                    check(!path.try_exists()?)?;
                    parts.push((path, chunk));
                }
                for (path, chunk) in parts {
                    File::create_new(path)?.write_all(chunk.concat().as_bytes())?
                }
            }
            "shuf" => {
                let count = if args.first() == Some(&"-n") {
                    args = &args[1..];
                    number(take(&mut args)?)?
                } else {
                    LIMIT
                };
                let data = self.source(args, stdin)?;
                let mut lines = data.lines().collect::<Vec<_>>();
                use std::hash::{BuildHasher, RandomState};
                let rng = RandomState::new();
                for i in (1..lines.len()).rev() {
                    let j = ((rng.hash_one(i) as u128 * (i as u128 + 1)) >> 64) as usize;
                    lines.swap(i, j)
                }
                for s in lines.into_iter().take(count) {
                    row(&mut out, s)?
                }
            }
            "diff" | "comm" => {
                let flags = files::flags(&mut args, if cmd == "diff" { "uq" } else { "123" })?;
                let [a, b] = args else { return Err(bad()) };
                let (x, y) = (self.source(&[a], stdin)?, self.source(&[b], stdin)?);
                if cmd == "diff" {
                    self.session.status = u8::from(x != y);
                    return diff(a, b, &x, &y, flags.contains('q'));
                }
                check(x.lines().is_sorted() && y.lines().is_sorted())?;
                let mut left = x.lines().peekable();
                let mut right = y.lines().peekable();
                let visible = [
                    !flags.contains('1'),
                    !flags.contains('2'),
                    !flags.contains('3'),
                ];
                while left.peek().is_some() || right.peek().is_some() {
                    let (idx, line) = match (left.peek(), right.peek()) {
                        (Some(l), Some(r)) if l == r => {
                            right.next();
                            (2, left.next())
                        }
                        (Some(l), Some(r)) if l > r => (1, right.next()),
                        (None, Some(_)) => (1, right.next()),
                        _ => (0, left.next()),
                    };
                    if visible[idx] {
                        for _ in visible[..idx].iter().filter(|x| **x) {
                            push(&mut out, "\t")?
                        }
                        row(&mut out, line.ok_or_else(bad)?)?;
                    }
                }
            }
            _ => return Err(bad()),
        }
        Ok(out)
    }
    fn grep(&mut self, mut args: &[&str], stdin: &str) -> Result<String> {
        let mut flags = String::new();
        let mut context = 0;
        while args
            .first()
            .is_some_and(|s| s.starts_with('-') && *s != "-")
        {
            let arg = take(&mut args)?;
            if arg == "--" {
                break;
            }
            if let Some((opts, n)) = arg[1..].split_once('C') {
                flags.push_str(opts);
                context = number(if n.is_empty() { take(&mut args)? } else { n })?;
                check(context <= LIMIT)?;
            } else {
                flags.push_str(&arg[1..])
            }
        }
        check(flags.chars().all(|c| "ErCconwiFvhlHq".contains(c)))?;
        let has = |k| flags.contains(k);
        check(!(has('F') && has('E')))?;
        let mut pattern = Pattern::new(take(&mut args)?, &flags)?;
        let mut sources = Vec::new();
        if args.is_empty() {
            args = if has('r') { &["."] } else { &["-"] }
        }
        let mut visited = 0;
        for &name in args {
            if has('r') && name != "-" {
                for (path, meta, _) in self.walk(name, 64)? {
                    visited += 1;
                    check(visited <= 4096)?;
                    if meta.is_file() {
                        sources.push(path)
                    }
                }
            } else {
                sources.push(name.to_owned())
            }
        }
        let label = (sources.len() > 1 || has('r') || has('H')) && !has('h');
        let mut out = String::new();
        let mut any = false;
        let mut bytes = 0;
        for name in sources {
            let data = self.source(&[&name], stdin)?;
            bytes += data.len();
            limit(bytes)?;
            let lines = data.lines().collect::<Vec<_>>();
            let prefix = |i: usize, sep: char| -> String {
                let mut s = String::new();
                if label {
                    s.push_str(&name);
                    s.push(sep)
                }
                if has('n') {
                    s.push_str(&(i + 1).to_string());
                    s.push(sep)
                }
                s
            };
            let mut count = 0;
            let mut selected = vec![false; lines.len()];
            for (i, line) in lines.iter().enumerate() {
                let hits = pattern.matches(line)?;
                if hits.is_empty() != has('v') {
                    continue;
                }
                any = true;
                if has('q') {
                    return Ok(out);
                }
                count += 1;
                if has('l') {
                    row(&mut out, &name)?;
                    break;
                }
                selected[i] = true;
                if has('o') && !has('c') {
                    for (start, end) in hits {
                        if start == end {
                            continue;
                        }
                        push(&mut out, &prefix(i, ':'))?;
                        row(&mut out, &line[start..end])?
                    }
                }
            }
            if has('q') || has('l') {
                continue;
            }
            if has('c') {
                if label {
                    push(&mut out, &format!("{name}:"))?
                }
                row(&mut out, &count.to_string())?;
            } else if !has('o') {
                let mut shown = 0;
                for (i, _) in selected.iter().enumerate().filter(|(_, v)| **v) {
                    let start = i.saturating_sub(context);
                    if context > 0 && shown > 0 && start > shown {
                        row(&mut out, "--")?
                    }
                    for n in start.max(shown)..(i + context + 1).min(lines.len()) {
                        push(&mut out, &prefix(n, if selected[n] { ':' } else { '-' }))?;
                        row(&mut out, lines[n])?;
                        shown = n + 1;
                    }
                }
            }
        }
        self.session.status = u8::from(!any);
        if !any && !has('c') && !has('q') {
            return Err(io::Error::other("no match"));
        }
        Ok(out)
    }
}
fn sed(expr: &str, flags: &str, data: &str) -> Result<String> {
    let mut out = String::new();
    let mut range = 1..=usize::MAX;
    let mut address = None;
    let mut sub = None;
    let print;
    let mut delete = false;
    if let Some(body) = expr.strip_prefix('s') {
        let sep = body.chars().next().ok_or_else(bad)?;
        let fields = body[sep.len_utf8()..].split(sep).collect::<Vec<_>>();
        let [from, to, opt] = fields.as_slice() else {
            return Err(bad());
        };
        check(!from.is_empty() && opt.chars().all(|c| "gip".contains(c)))?;
        print = opt.contains('p');
        sub = Some((
            Pattern::new(from, &format!("{flags}{opt}"))?,
            *to,
            opt.contains('g'),
        ));
    } else {
        delete = expr.ends_with('d');
        print = expr.ends_with('p');
        check(delete || print)?;
        let addr = expr[..expr.len() - 1].trim();
        if let Some(s) = addr.strip_prefix('/') {
            address = Some(Pattern::new(s.strip_suffix('/').ok_or_else(bad)?, flags)?);
        } else if !addr.is_empty() {
            let (lo, hi) = addr.split_once(',').unwrap_or((addr, addr));
            let n = |s: &str| {
                if s == "$" {
                    Ok(data.lines().count())
                } else {
                    number(s)
                }
            };
            range = n(lo)?..=n(hi)?;
            check(*range.start() > 0 || data.is_empty())?;
        }
    }
    for (idx, line) in data.lines().enumerate() {
        let selected = if let Some(p) = &mut address {
            !p.matches(line)?.is_empty()
        } else {
            range.contains(&(idx + 1))
        };
        if selected && delete {
            continue;
        }
        let mut changed = String::new();
        let mut matched = selected;
        let value = if let Some((pattern, to, global)) = &mut sub {
            let mut cursor = 0;
            matched = false;
            for (start, end) in pattern.matches(line)? {
                matched = true;
                push(&mut changed, &line[cursor..start])?;
                for (n, literal) in to.split('&').enumerate() {
                    if n != 0 {
                        push(&mut changed, &line[start..end])?
                    }
                    push(&mut changed, literal)?
                }
                cursor = end;
                if !*global {
                    break;
                }
            }
            push(&mut changed, &line[cursor..])?;
            &changed
        } else {
            line
        };
        if matched && print {
            row(&mut out, value)?
        }
        if !flags.contains('n') {
            row(&mut out, value)?
        }
    }
    Ok(out)
}
// A single unified hunk, with common edges trimmed. No quadratic LCS table.
fn diff(a: &str, b: &str, x: &str, y: &str, quiet: bool) -> Result<String> {
    if x == y {
        return Ok(String::new());
    }
    if quiet {
        return Ok(format!("Files {a} and {b} differ\n"));
    }
    let left = x.split_inclusive('\n').collect::<Vec<_>>();
    let right = y.split_inclusive('\n').collect::<Vec<_>>();
    let skip = left.iter().zip(&right).take_while(|(x, y)| x == y).count();
    let tail = left[skip..]
        .iter()
        .rev()
        .zip(right[skip..].iter().rev())
        .take_while(|(x, y)| x == y)
        .count();
    let sides = [
        &left[skip..left.len() - tail],
        &right[skip..right.len() - tail],
    ];
    let spec = |n: usize| format!("{},{}", skip + usize::from(n > 0), n);
    let mut out = format!(
        "--- {a}\n+++ {b}\n@@ -{} +{} @@\n",
        spec(sides[0].len()),
        spec(sides[1].len())
    );
    for (mark, lines) in ["-", "+"].into_iter().zip(sides) {
        for line in lines {
            push(&mut out, mark)?;
            push(&mut out, line)?;
            if !line.ends_with('\n') {
                row(&mut out, "\n\\ No newline at end of file")?
            }
        }
    }
    Ok(out)
}

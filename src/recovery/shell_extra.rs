// SPDX-License-Identifier: MIT
use super::*;

impl Shell<'_> {
    pub(super) fn extra(&mut self, cmd: &str, mut args: &[&str], stdin: &str) -> Result<String> {
        let mut out = String::new();
        match cmd {
            "fmt" => {
                let mut width = 75;
                if let ["-w", w, rest @ ..] = args {
                    width = number(w)?;
                    args = rest
                }
                check((1..=4096).contains(&width))?;
                let mut col = 0;
                for line in self.source(args, stdin)?.lines() {
                    if line.trim().is_empty() {
                        if col != 0 {
                            push(&mut out, "\n")?
                        }
                        col = 0;
                        push(&mut out, "\n")?;
                    }
                    for word in line.split_whitespace() {
                        let n = word.chars().count();
                        if col > 0 {
                            if col + 1 + n > width {
                                push(&mut out, "\n")?;
                                col = 0
                            } else {
                                push(&mut out, " ")?;
                                col += 1
                            }
                        }
                        push(&mut out, word)?;
                        col += n;
                    }
                }
                if col != 0 {
                    push(&mut out, "\n")?
                }
            }
            "fd" | "locate" => {
                let (pat, base) = match (cmd, args) {
                    ("fd", [pat, path]) => (*pat, *path),
                    ("fd", [pat]) => (*pat, "."),
                    ("locate", [pat]) => (*pat, "/"),
                    _ => return Err(bad()),
                };
                let mut pattern =
                    pattern::Pattern::new(pat, if cmd == "locate" { "F" } else { "E" })?;
                for (path, _, _) in self.walk(base, 64)?.into_iter().skip(1) {
                    let test = if cmd == "fd" {
                        path.rsplit('/').next().ok_or_else(bad)?
                    } else {
                        &path
                    };
                    if !pattern.matches(test)?.is_empty() {
                        row(&mut out, &path)?;
                    }
                }
            }
            "rg" => {
                let flags = files::flags(&mut args, "inFvwlco")?;
                let (pat, paths) = args.split_first().ok_or_else(bad)?;
                let opts = format!(
                    "-{flags}{}{}",
                    if flags.contains('F') { "" } else { "E" },
                    if paths.is_empty() && !stdin.is_empty() {
                        ""
                    } else {
                        "r"
                    }
                );
                let mut params = vec![opts.as_str(), "--", pat];
                params.extend_from_slice(paths);
                return self.text("grep", &params, stdin);
            }
            "rename" => {
                let [from, to, name] = args else {
                    return Err(bad());
                };
                check(!from.is_empty() && !to.contains('/'))?;
                let src = self.path(name)?;
                let old = src.file_name().and_then(|s| s.to_str()).ok_or_else(bad)?;
                let new = old.replacen(from, to, 1);
                check(old != new && crate::files::valid(&new) && src.is_file())?;
                let dst = self.path(&self.name(&src.with_file_name(new))?)?;
                check(!dst.try_exists()?)?;
                fs::rename(src, dst)?;
            }
            "strings" => {
                let mut data = Vec::new();
                if args.is_empty() {
                    args = &["-"];
                }
                for name in args {
                    if *name == "-" {
                        data.extend_from_slice(stdin.as_bytes());
                    } else {
                        File::open(self.path(name)?)?
                            .take(LIMIT as u64 + 1)
                            .read_to_end(&mut data)?;
                    }
                    limit(data.len())?;
                    for piece in data
                        .split(|b| !matches!(b, 32..=126 | 9))
                        .filter(|s| s.len() >= 4)
                    {
                        row(&mut out, std::str::from_utf8(piece).map_err(|_| bad())?)?;
                    }
                    data.clear();
                }
            }
            _ => return Err(bad()),
        }
        Ok(out)
    }
}

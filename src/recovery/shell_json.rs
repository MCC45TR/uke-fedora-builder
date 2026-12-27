// SPDX-License-Identifier: MIT
//! Bounded JSON selection for inspecting reports, not a general evaluator.
use super::*;

struct Node<'a> {
    raw: &'a str,
    text: Option<String>,
    items: Vec<(String, Self)>,
}
struct Reader<'a> {
    s: &'a str,
    remaining: usize,
}
impl<'a> Reader<'a> {
    fn skip(&mut self) {
        self.s = self.s.trim_start_matches([' ', '\n', '\t', '\r']);
    }
    fn eat(&mut self, c: char) -> bool {
        self.skip();
        if let Some(s) = self.s.strip_prefix(c) {
            self.s = s;
            true
        } else {
            false
        }
    }
    fn next(&mut self) -> Result<char> {
        let c = self.s.chars().next().ok_or_else(bad)?;
        self.s = &self.s[c.len_utf8()..];
        Ok(c)
    }
    fn hex(&mut self) -> Result<u16> {
        let mut code = 0u16;
        for _ in 0..4 {
            code = code * 16 + self.next()?.to_digit(16).ok_or_else(bad)? as u16
        }
        Ok(code)
    }
    fn string(&mut self) -> Result<String> {
        check(self.eat('"'))?;
        let mut text = String::new();
        loop {
            match self.next()? {
                '"' => return Ok(text),
                '\\' => text.push(match self.next()? {
                    c @ ('"' | '/' | '\\') => c,
                    'n' => '\n',
                    'r' => '\r',
                    'b' => '\x08',
                    'f' => '\x0c',
                    't' => '\t',
                    'u' => {
                        let code = self.hex()?;
                        let scalar = if (0xd800..=0xdbff).contains(&code) {
                            check(self.next()? == '\\' && self.next()? == 'u')?;
                            let low = self.hex()?;
                            check((0xdc00..=0xdfff).contains(&low))?;
                            65536 + ((code as u32 - 0xd800) << 10) + (low as u32 - 0xdc00)
                        } else {
                            code as u32
                        };
                        char::from_u32(scalar).ok_or_else(bad)?
                    }
                    _ => return Err(bad()),
                }),
                c if c >= '\x20' => text.push(c),
                _ => return Err(bad()),
            }
        }
    }
    fn node(&mut self, depth: usize) -> Result<Node<'a>> {
        check(depth <= 32 && self.remaining > 0)?;
        self.remaining -= 1;
        self.skip();
        let start = self.s;
        let mut items = Vec::new();
        let mut text = None;
        let object = self.eat('{');
        if object || self.eat('[') {
            let end = if object { '}' } else { ']' };
            if !self.eat(end) {
                loop {
                    let name = if object {
                        let key = self.string()?;
                        check(self.eat(':'))?;
                        key
                    } else {
                        String::new()
                    };
                    items.push((name, self.node(depth + 1)?));
                    if self.eat(end) {
                        break;
                    }
                    check(self.eat(','))?
                }
            }
        } else if self.s.starts_with('"') {
            text = Some(self.string()?);
        } else if let Some(k) = ["true", "false", "null"]
            .iter()
            .find(|&k| self.s.starts_with(k))
        {
            self.s = &self.s[k.len()..]
        } else {
            let digits = |s: &mut &'a str| -> Result<()> {
                let rest = s.trim_start_matches(|c: char| c.is_ascii_digit());
                check(rest.len() < s.len())?;
                *s = rest;
                Ok(())
            };
            self.s = self.s.strip_prefix('-').unwrap_or(self.s);
            if let Some(rest) = self.s.strip_prefix('0') {
                self.s = rest
            } else {
                digits(&mut self.s)?
            }
            if let Some(rest) = self.s.strip_prefix('.') {
                self.s = rest;
                digits(&mut self.s)?
            }
            if let Some(rest) = self.s.strip_prefix(['e', 'E']) {
                self.s = rest.strip_prefix(['+', '-']).unwrap_or(rest);
                digits(&mut self.s)?
            }
        }
        Ok(Node {
            raw: &start[..start.len() - self.s.len()],
            items,
            text,
        })
    }
}
pub(super) fn run(expr: &str, raw: bool, data: &str) -> Result<String> {
    let mut input = Reader {
        s: data,
        remaining: 4096,
    };
    let root = input.node(0)?;
    input.skip();
    check(input.s.is_empty())?;
    let null = Node {
        raw: "null",
        items: Vec::new(),
        text: None,
    };
    let mut selected = vec![&root];
    let mut out = String::new();
    let mut stages = expr.split('|').map(str::trim).peekable();
    while let Some(stage) = stages.next() {
        if stage == "length" {
            check(stages.peek().is_none())?;
            for n in selected {
                let count = if let Some(s) = &n.text {
                    s.chars().count()
                } else {
                    check(n.raw.starts_with(['{', '[']) || n.raw == "null")?;
                    n.items.len()
                };
                row(&mut out, &count.to_string())?;
            }
            return Ok(out);
        }
        if stage == "." {
            continue;
        }
        let mut path = stage;
        check(path.starts_with('.'))?;
        while !path.is_empty() {
            let mut result = Vec::new();
            if let Some(tail) = path.strip_prefix('.') {
                if tail.starts_with('[') {
                    path = tail;
                    continue;
                }
                let end = tail.find(['.', '[']).unwrap_or(tail.len());
                let name = &tail[..end];
                check(!name.is_empty() && name.chars().all(|c| c.is_alphanumeric() || c == '_'))?;
                for node in selected {
                    check(node.raw.starts_with('{') || node.raw == "null")?;
                    result.push(
                        node.items
                            .iter()
                            .rev()
                            .find(|(k, _)| k == name)
                            .map_or(&null, |(_, v)| v),
                    );
                }
                path = &tail[end..];
            } else {
                let (index, rest) = path
                    .strip_prefix('[')
                    .and_then(|s| s.split_once(']'))
                    .ok_or_else(bad)?;
                for node in selected {
                    if index.is_empty() {
                        check(node.raw.starts_with(['{', '[']))?;
                        result.extend(node.items.iter().map(|(_, n)| n));
                    } else {
                        check(node.raw.starts_with('[') || node.raw == "null")?;
                        result.push(node.items.get(number(index)?).map_or(&null, |(_, n)| n))
                    }
                }
                path = rest;
            }
            selected = result;
        }
    }
    for n in selected {
        if raw {
            if let Some(text) = &n.text {
                row(&mut out, text)?;
                continue;
            }
        }
        let mut quoted = false;
        let mut escaped = false;
        for c in n.raw.chars() {
            if !quoted && c.is_ascii_whitespace() {
                continue;
            }
            if c == '"' && !escaped {
                quoted = !quoted
            }
            escaped = c == '\\' && !escaped;
            out.push(c)
        }
        push(&mut out, "\n")?;
    }
    Ok(out)
}

pub(crate) fn manifest(data: &str) -> Result<std::collections::BTreeMap<String, String>> {
    let mut input = Reader {
        s: data,
        remaining: 8192,
    };
    let root = input.node(0)?;
    input.skip();
    check(input.s.is_empty() && root.raw.starts_with('{'))?;
    let mut map = std::collections::BTreeMap::new();
    for (k, v) in root.items {
        check(!map.contains_key(&k))?;
        map.insert(k, v.text.unwrap_or_default());
    }
    Ok(map)
}

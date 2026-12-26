// SPDX-License-Identifier: MIT
//! A field/number expression grammar only. No system(), pipes, I/O or loops.
use super::*;
enum Value<'a> {
    Field(usize),
    Nr,
    Nf,
    Last,
    Literal(&'a str),
    Number(f64),
    Math(char, Box<Value<'a>>, Box<Value<'a>>),
}
fn num(s: &str) -> Result<f64> {
    s.parse()
        .ok()
        .filter(|n: &f64| n.is_finite())
        .ok_or_else(bad)
}
fn parse(s: &str, depth: usize) -> Result<Value<'_>> {
    check(depth < 12)?;
    let s = s.trim();
    if s.len() >= 2 && s.starts_with('"') && s.ends_with('"') {
        return Ok(Value::Literal(&s[1..s.len() - 1]));
    }
    if let Ok(n) = num(s) {
        return Ok(Value::Number(n));
    }
    for ops in ["+-", "*/%"] {
        let mut parens = 0i32;
        for (i, c) in s.char_indices().rev() {
            match c {
                ')' => parens += 1,
                '(' => parens -= 1,
                _ if parens == 0 && i > 0 && ops.contains(c) => {
                    return Ok(Value::Math(
                        c,
                        Box::new(parse(&s[..i], depth + 1)?),
                        Box::new(parse(&s[i + 1..], depth + 1)?),
                    ))
                }
                _ => (),
            }
        }
    }
    if let Some(body) = s.strip_prefix('(').and_then(|s| s.strip_suffix(')')) {
        return parse(body, depth + 1);
    }
    Ok(match s {
        "NR" => Value::Nr,
        "NF" => Value::Nf,
        "$NF" => Value::Last,
        _ => Value::Field(number(s.strip_prefix('$').ok_or_else(bad)?)?),
    })
}
struct Record<'a> {
    nr: usize,
    fields: Vec<&'a str>,
    line: &'a str,
}
impl Record<'_> {
    fn render(&self, expr: &Value<'_>) -> Result<String> {
        Ok(match expr {
            Value::Nr => self.nr.to_string(),
            Value::Nf => self.fields.len().to_string(),
            Value::Last => self.fields.last().unwrap_or(&"").to_string(),
            Value::Field(0) => self.line.to_owned(),
            Value::Field(i) => self.fields.get(i - 1).unwrap_or(&"").to_string(),
            Value::Literal(s) => s.to_string(),
            Value::Number(n) => n.to_string(),
            Value::Math(op, x, y) => {
                let a = num(&self.render(x)?)?;
                let b = num(&self.render(y)?)?;
                let n = match op {
                    '+' => a + b,
                    '-' => a - b,
                    '*' => a * b,
                    '/' => a / b,
                    '%' => a % b,
                    _ => return Err(bad()),
                };
                check(n.is_finite())?;
                n.to_string()
            }
        })
    }
}
pub(super) fn run(prog: &str, sep: Option<&str>, input: &str) -> Result<String> {
    let (cond, action) = prog.trim().split_once('{').unwrap_or((prog, "print}"));
    let mut pattern = None;
    let mut condition = None;
    let cond = cond.trim();
    if let Some(pat) = cond.strip_prefix('/') {
        pattern = Some(Pattern::new(pat.strip_suffix('/').ok_or_else(bad)?, "E")?);
    } else if !cond.is_empty() {
        for op in ["==", "!=", ">=", "<=", ">", "<"] {
            if let Some((x, y)) = cond.split_once(op) {
                condition = Some((op, parse(x, 0)?, parse(y, 0)?));
                break;
            }
        }
        check(condition.is_some())?;
    }
    let print = action
        .trim()
        .strip_suffix('}')
        .ok_or_else(bad)?
        .trim()
        .trim_end_matches(';')
        .strip_prefix("print")
        .ok_or_else(bad)?
        .trim();
    let exprs = if print.is_empty() {
        vec![Value::Field(0)]
    } else {
        print
            .split(',')
            .map(|s| parse(s, 0))
            .collect::<Result<Vec<_>>>()?
    };
    check(exprs.len() <= 16)?;
    let mut out = String::new();
    for (i, line) in input.lines().enumerate() {
        if let Some(pat) = &mut pattern {
            if pat.matches(line)?.is_empty() {
                continue;
            }
        }
        let fields = match sep {
            None | Some(" ") => line.split_whitespace().collect(),
            Some("\\t") => line.split('\t').collect(),
            Some(delim) if !delim.is_empty() => line.split(delim).collect(),
            _ => return Err(bad()),
        };
        let rec = Record {
            line,
            fields,
            nr: i + 1,
        };
        if let Some((op, x, y)) = &condition {
            let (a, b) = (rec.render(x)?, rec.render(y)?);
            let cmp = match (num(&a), num(&b)) {
                (Ok(x), Ok(y)) => x.partial_cmp(&y).ok_or_else(bad)?,
                _ => a.cmp(&b),
            };
            let keep = match *op {
                "==" => cmp.is_eq(),
                "!=" => !cmp.is_eq(),
                ">=" => cmp.is_ge(),
                "<=" => cmp.is_le(),
                ">" => cmp.is_gt(),
                "<" => cmp.is_lt(),
                _ => return Err(bad()),
            };
            if !keep {
                continue;
            }
        }
        for (i, expr) in exprs.iter().enumerate() {
            if i != 0 {
                push(&mut out, " ")?
            }
            push(&mut out, &rec.render(expr)?)?;
        }
        push(&mut out, "\n")?;
    }
    Ok(out)
}

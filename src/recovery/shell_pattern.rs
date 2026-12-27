// SPDX-License-Identifier: MIT
//! Small ERE subset. A backward pass over a Thompson machine finds the
//! longest end at each possible start. No recursion over the input.
use super::{bad, check, io, Result};

enum Test {
    Any,
    Literal(char),
    Class(bool, Vec<(char, char)>),
}
impl Test {
    fn accepts(&self, c: char, fold: bool) -> bool {
        let normalize = |v: char| {
            if fold {
                v.to_lowercase().next().unwrap_or(v)
            } else {
                v
            }
        };
        let c = normalize(c);
        match self {
            Self::Any => true,
            Self::Literal(x) => normalize(*x) == c,
            Self::Class(neg, ranges) => {
                *neg != ranges
                    .iter()
                    .any(|&(lo, hi)| (normalize(lo)..=normalize(hi)).contains(&c))
            }
        }
    }
}
enum Expr {
    Take(Test),
    Anchor(bool),
    Seq(Vec<Self>),
    Or(Vec<Self>),
    Repeat(Box<Self>, char),
}
fn parse(
    it: &mut std::iter::Peekable<std::str::Chars<'_>>,
    depth: usize,
    extended: bool,
) -> Result<Expr> {
    check(depth <= 16)?;
    let mut arms = Vec::new();
    loop {
        let mut seq = Vec::new();
        while let Some(&c) = it.peek() {
            if extended && matches!(c, ')' | '|') {
                break;
            }
            it.next();
            let mut atom = match c {
                '^' | '$' => Expr::Anchor(c == '^'),
                '.' => Expr::Take(Test::Any),
                '[' => {
                    let neg = it.next_if_eq(&'^').is_some();
                    let mut ranges = Vec::new();
                    loop {
                        let lo = it.next().ok_or_else(bad)?;
                        if lo == ']' {
                            break;
                        }
                        check(lo != '[')?;
                        let hi = if it.next_if_eq(&'-').is_some() {
                            if it.peek() == Some(&']') {
                                ranges.push(('-', '-'));
                                lo
                            } else {
                                it.next().ok_or_else(bad)?
                            }
                        } else {
                            lo
                        };
                        check(lo <= hi)?;
                        ranges.push((lo, hi));
                    }
                    check(!ranges.is_empty())?;
                    Expr::Take(Test::Class(neg, ranges))
                }
                '(' if extended => {
                    let group = parse(it, depth + 1, true)?;
                    check(it.next() == Some(')'))?;
                    group
                }
                '\\' => {
                    let c = it.next().ok_or_else(bad)?;
                    check(!c.is_ascii_digit())?;
                    Expr::Take(Test::Literal(c))
                }
                '*' => return Err(bad()),
                '+' | '?' | '{' | '}' if extended => return Err(bad()),
                _ => Expr::Take(Test::Literal(c)),
            };
            if let Some(rep) = it.next_if(|c| *c == '*' || (extended && matches!(c, '+' | '?'))) {
                atom = Expr::Repeat(Box::new(atom), rep);
            }
            seq.push(atom);
        }
        arms.push(Expr::Seq(seq));
        if !extended || it.next_if_eq(&'|').is_none() {
            break;
        }
    }
    Ok(Expr::Or(arms))
}

#[derive(Default)]
struct State {
    test: Option<(Test, usize)>,
    // Incoming epsilon transitions, optionally anchored.
    incoming: Vec<(usize, Option<bool>)>,
}
pub(super) struct Pattern {
    states: Vec<State>,
    start: usize,
    fold: bool,
    word: bool,
    budget: usize,
    cost: usize,
}
impl Pattern {
    pub(super) fn new(s: &str, flags: &str) -> Result<Self> {
        check(s.len() <= 512)?;
        let expr = if flags.contains('F') {
            Expr::Seq(s.chars().map(|c| Expr::Take(Test::Literal(c))).collect())
        } else {
            let mut it = s.chars().peekable();
            let e = parse(&mut it, 0, flags.contains('E'))?;
            check(it.next().is_none())?;
            e
        };
        let mut machine = Self {
            states: vec![State::default()],
            start: 0,
            fold: flags.contains('i'),
            word: flags.contains('w'),
            budget: 16_000_000,
            cost: s.len() + 1,
        };
        machine.start = machine.compile(expr, 0);
        Ok(machine)
    }
    fn node(&mut self) -> usize {
        self.states.push(State::default());
        self.states.len() - 1
    }
    fn compile(&mut self, e: Expr, end: usize) -> usize {
        match e {
            Expr::Seq(v) => v
                .into_iter()
                .rev()
                .fold(end, |next, e| self.compile(e, next)),
            Expr::Or(mut v) if v.len() == 1 => self.compile(v.pop().unwrap(), end),
            Expr::Or(v) => {
                let head = self.node();
                for branch in v {
                    let target = self.compile(branch, end);
                    self.states[target].incoming.push((head, None));
                }
                head
            }
            Expr::Anchor(first) => {
                let head = self.node();
                self.states[end].incoming.push((head, Some(first)));
                head
            }
            Expr::Take(test) => {
                let head = self.node();
                self.states[head].test = Some((test, end));
                head
            }
            Expr::Repeat(inner, mode) => {
                let split = self.node();
                let body = self.compile(*inner, if mode == '?' { end } else { split });
                self.states[end].incoming.push((split, None));
                self.states[body].incoming.push((split, None));
                if mode == '+' {
                    body
                } else {
                    split
                }
            }
        }
    }
    pub(super) fn matches(&mut self, s: &str) -> Result<Vec<(usize, usize)>> {
        self.budget = self
            .budget
            .checked_sub((1 + s.len()) * self.cost)
            .ok_or_else(|| io::Error::other("pattern work limit"))?;
        let word = |c: char| c.is_alphanumeric() || c == '_';
        let mut ends = Vec::new();
        let mut next = vec![None; self.states.len()];
        let mut cur = next.clone();
        let mut pending = Vec::new();
        let mut chars = s.char_indices().rev().peekable();
        let mut pos = None;
        loop {
            let i = pos.map_or(s.len(), |(i, _)| i);
            if i % 1024 == 0 {
                super::session::tick()?
            }
            cur.fill(None);
            if !self.word || !pos.is_some_and(|(_, c)| word(c)) {
                cur[0] = Some(i);
                pending.push(0);
            }
            if let Some((_, ch)) = pos {
                for (idx, state) in self.states.iter().enumerate() {
                    if let Some((test, dst)) = &state.test {
                        if next[*dst].is_some() && test.accepts(ch, self.fold) {
                            cur[idx] = next[*dst];
                            pending.push(idx);
                        }
                    }
                }
            }
            while let Some(idx) = pending.pop() {
                for &(src, anchor) in &self.states[idx].incoming {
                    self.budget = self
                        .budget
                        .checked_sub(1)
                        .ok_or_else(|| io::Error::other("pattern work limit"))?;
                    if cur[src] < cur[idx]
                        && anchor.is_none_or(|first| if first { i == 0 } else { i == s.len() })
                    {
                        cur[src] = cur[idx];
                        pending.push(src);
                    }
                }
            }
            if let Some(end) = cur[self.start] {
                if !self.word || !chars.peek().is_some_and(|&(_, c)| word(c)) {
                    ends.push((i, end));
                }
            }
            std::mem::swap(&mut next, &mut cur);
            pos = chars.next();
            if pos.is_none() {
                break;
            }
        }
        ends.reverse();
        let mut after = None;
        ends.retain(|&(i, j)| {
            if after.is_some_and(|end| i < end || (i == end && i == j)) {
                return false;
            }
            after = Some(j);
            true
        });
        Ok(ends)
    }
}
#[test]
fn longest_matches() {
    let mut p = Pattern::new("(err(or)?|x)+[0-9]*", "Eiw").unwrap();
    assert_eq!(p.matches("Error5 xxx * xtra").unwrap(), [(0, 6), (7, 10)]);
    assert_eq!(
        Pattern::new("^a.*z$", "E").unwrap().matches("açz").unwrap(),
        [(0, 4)]
    );
    assert!(Pattern::new("(oops", "E").is_err());
    assert!(Pattern::new("[x-a]", "E").is_err());
    assert!(Pattern::new("(a*)*z", "E")
        .unwrap()
        .matches(&"a".repeat(1024))
        .unwrap()
        .is_empty());
}

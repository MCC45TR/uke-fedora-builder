// SPDX-License-Identifier: MIT
//! Read-only summaries. Walk only through directory descriptors, never links.
use super::*;
use std::fmt::Write as _;

#[derive(Default)]
struct Scan {
    visited: usize,
    skipped: usize,
    memory: usize,
    bytes: u64,
    files: usize,
    largest: BTreeMap<String, u64>,
    sizes: BTreeMap<u64, Vec<(String, Stamp)>>,
}
impl Scan {
    fn walk(
        &mut self,
        job: &Job,
        dir: &File,
        prefix: &str,
        depth: usize,
        duplicates: bool,
    ) -> io::Result<()> {
        if depth > 48 {
            return Err(error(75));
        }
        let initial = Stamp::new(&dir.metadata()?)?;
        for item in fs::read_dir(handle(dir))? {
            advance(job, 0)?;
            self.visited += 1;
            if self.visited > 50000 {
                return Err(error(75));
            }
            let Some(leaf) = item?.file_name().into_string().ok().filter(|s| valid(s)) else {
                self.skipped += 1;
                continue;
            };
            let path = format!("{prefix}{leaf}");
            self.memory += path.len() + 192;
            if self.memory > 16 << 20 || path.len() > 4095 {
                return Err(error(75));
            }
            let file = match open(dir, &leaf, PATH) {
                Ok(f) => f,
                Err(e) if matches!(e.raw_os_error(), Some(13 | 18 | 40)) => {
                    self.skipped += 1;
                    continue;
                }
                Err(e) => return Err(e),
            };
            let Ok(stamp) = Stamp::new(&file.metadata()?) else {
                self.skipped += 1;
                continue;
            };
            let before = self.bytes;
            if stamp.dir {
                match self.walk(job, &file, &format!("{path}/"), depth + 1, duplicates) {
                    Err(e) if e.raw_os_error() == Some(13) => self.skipped += 1,
                    result => result?,
                }
            } else {
                self.bytes = self
                    .bytes
                    .checked_add(stamp.size)
                    .ok_or_else(|| error(75))?;
                self.files += 1;
                if duplicates && stamp.size > 0 {
                    self.sizes
                        .entry(stamp.size)
                        .or_default()
                        .push((path, stamp));
                }
            }
            if depth == 0 {
                self.largest.insert(leaf, self.bytes - before);
            }
        }
        initial.verify(dir)
    }
    fn report(self, job: &Job, dir: &File, duplicates: bool) -> io::Result<String> {
        let mut out = format!(
            "{} B   ·   {} files   ·   {} skipped\n",
            self.bytes, self.files, self.skipped
        );
        if !duplicates {
            let mut rows: Vec<_> = self.largest.into_iter().collect();
            rows.sort_by_key(|(_, bytes)| std::cmp::Reverse(*bytes));
            writeln!(out, "{} B free", space(dir, 0, 0)?).unwrap();
            for (i, (name, bytes)) in rows.iter().enumerate() {
                if i == 250 {
                    out.push_str("…\n");
                    break;
                }
                let share = (*bytes as f64 * 100.0) / self.bytes.max(1) as f64;
                writeln!(out, "{share:5.1}%   {bytes} B   {name}").unwrap();
            }
            return Ok(out);
        }
        let candidates = self.sizes.iter().rev().filter(|(_, v)| v.len() > 1);
        let total: u64 = candidates
            .clone()
            .map(|(size, v)| size * v.len() as u64)
            .sum();
        if total > 32 << 30 {
            return Err(error(27));
        }
        job.lock().unwrap().total = total;
        let mut groups = 0;
        // Size alone is never sufficient. Compare SHA-256 of all candidate bytes.
        for (size, entries) in candidates {
            let mut digests: BTreeMap<String, Vec<String>> = BTreeMap::new();
            for (path, stamp) in entries {
                advance(job, 0)?;
                let file = open(dir, path, PATH)?;
                stamp.verify(&file)?;
                let f = File::open(handle(&file))?;
                let digest = exchange_tools::hash(f, *size, Some(job))?;
                stamp.verify(&file)?;
                digests.entry(digest).or_default().push(path.clone());
            }
            for (hash, mut paths) in digests {
                if paths.len() < 2 {
                    continue;
                }
                groups += 1;
                paths.sort();
                writeln!(out, "\n#{groups}   {size} B   SHA-256 {}…", &hash[..16]).unwrap();
                for p in paths {
                    writeln!(out, "  {p}").unwrap();
                    if out.len() > 120 << 10 {
                        out.push_str("…\n");
                        return Ok(out);
                    }
                }
            }
        }
        writeln!(out, "{groups} matching groups (nonempty)").unwrap();
        Ok(out)
    }
}
impl Manager {
    pub(super) fn scan(&mut self, src: &str, duplicates: bool) -> io::Result<()> {
        let (root, path) = self.resolve(src)?;
        let dir = open(root, &path, DIR)?;
        let job = Arc::new(Mutex::new(State {
            phase: if duplicates { "duplicates" } else { "usage" },
            ..Default::default()
        }));
        let worker = job.clone();
        std::thread::Builder::new().spawn(move || {
            let mut scan = Scan::default();
            let result = scan
                .walk(&worker, &dir, "", 0, duplicates)
                .and_then(|_| scan.report(&worker, &dir, duplicates));
            let mut state = worker.lock().unwrap();
            state.phase = "listed";
            match result {
                Ok(text) => state.result = Some(text),
                Err(e) => state.failure = Some(code(e)),
            }
        })?;
        self.job = Some(job);
        Ok(())
    }
}

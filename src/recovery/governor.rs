// SPDX-License-Identifier: MIT
// Only change the governor. Policy limits, OPPs, voltage and thermal
// controls remain under the kernel and firmware throughout.
use std::{
    fs,
    path::{Path, PathBuf},
};
const MODES: [&str; 2] = ["schedutil", "powersave"];
const BASE: &str = "/sys/devices/system/cpu/cpufreq";
fn policies(dir: &Path) -> Option<Vec<(PathBuf, usize)>> {
    let mut found = Vec::new();
    for item in fs::read_dir(dir).ok()? {
        let p = item.ok()?.path();
        if !p
            .file_name()?
            .to_str()?
            .strip_prefix("policy")
            .is_some_and(|s| s.parse::<usize>().is_ok())
        {
            continue;
        }
        let list = crate::read(p.join("scaling_available_governors"));
        if !MODES
            .iter()
            .all(|&mode| list.split_ascii_whitespace().any(|s| s == mode))
        {
            return None;
        }
        let attr = p.join("scaling_governor");
        let cur = crate::read(&attr);
        found.push((attr, MODES.iter().position(|&s| s == cur)?));
    }
    (!found.is_empty()).then_some(found)
}
fn apply(rows: &[(PathBuf, usize)], target: usize, write: impl Fn(&Path, usize) -> bool) -> bool {
    if target >= MODES.len() || rows.is_empty() {
        return false;
    }
    for (i, (p, old)) in rows.iter().enumerate() {
        if *old != target && !write(p, target) {
            for (file, previous) in rows[..=i].iter().rev() {
                if *previous != target {
                    write(file, *previous);
                }
            }
            return false;
        }
    }
    true
}
pub(super) fn mode() -> i32 {
    policies(Path::new(BASE))
        .filter(|rows| rows.iter().all(|(_, m)| *m == rows[0].1))
        .map_or(-1, |rows| rows[0].1 as i32)
}
pub(super) fn set(target: usize) -> bool {
    if target >= MODES.len() {
        return false;
    }
    let Some(rows) = policies(Path::new(BASE)) else {
        return false;
    };
    let ok = apply(&rows, target, |p, m| {
        fs::write(p, MODES[m]).is_ok() && crate::read(p) == MODES[m]
    });
    crate::recovery_log::note(&format!(
        "cpu policies={} governor={} verified={ok}",
        rows.len(),
        MODES[target]
    ));
    ok
}
#[test]
fn rollback_on_partial_write() {
    let rows = vec![("p0".into(), 0), ("p1".into(), 0), ("p2".into(), 0)];
    let calls = std::cell::RefCell::new(Vec::new());
    assert!(!apply(&rows, 1, |p, m| {
        calls.borrow_mut().push(m);
        p != Path::new("p1")
    }));
    assert_eq!(calls.into_inner(), [1, 1, 0, 0]);
    assert!(!apply(&rows, 2, |_, _| panic!()));
    assert!(apply(&rows, 0, |_, _| panic!()));
}

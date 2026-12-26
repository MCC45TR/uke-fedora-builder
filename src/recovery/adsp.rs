// SPDX-License-Identifier: MIT
// Same full-set pins and order as the Senemos emergency ADSP loader.
// No firmware is distributed, no writable mount or private partition needed.
use std::{fs, path::Path};
const ORDER: &str = include_str!("emergency-adsp.sha256");
const PROFILES: &[(&str, usize, bool)] = &[
    (
        "be80c720c6a1beaf1c8f19d93fcc53b4c5a69695180b5b0254a685c9b540f1a6",
        25829350,
        false,
    ),
    (
        "e27fd22fcacb379396139cf5ebde487ccd230edb136585c8e01e7c549d50a825",
        25829406,
        false,
    ),
    (
        "e9edd3c45c8091f5afdeed11ea273e4ccc159588f4c4250b7b5e6aa3ad1adb87",
        25829398,
        false,
    ),
    (
        "99585f06a8935f15f3dbdba08980e3037abd3e7b857e6161b30193d13dbbb1f4",
        25914870,
        false,
    ),
    (
        "116e08f701aefacf0fe8241d367907c1ab9f918afbd1e01e8b980bdb8c42a9bf",
        25545582,
        true,
    ),
    (
        "07f3f4db22c7cb604eca14d6f201f29ad85c71b227af29f389b751f51fe53956",
        25593102,
        true,
    ),
    (
        "b115b1806a05784163ecc7a2dfe8060182eda839173dcc47eae7f9604a52a123",
        25593086,
        true,
    ),
];
pub(super) fn digest(data: &[u8]) -> Option<String> {
    unsafe extern "C" {
        fn SHA256(data: *const u8, n: usize, out: *mut u8) -> *mut u8;
    }
    let mut hash = [0; 32];
    if unsafe { SHA256(data.as_ptr(), data.len(), hash.as_mut_ptr()) }.is_null() {
        return None;
    }
    Some(hash.iter().map(|b| format!("{b:02x}")).collect())
}
fn allowed(rows: &str, total: usize, short: bool) -> bool {
    rows.lines().count() == 56
        && digest(rows.as_bytes()).is_some_and(|h| {
            PROFILES
                .iter()
                .any(|&(pin, size, layout)| (pin, size, layout) == (h.as_str(), total, short))
        })
}
fn collect(dir: &Path, stage: &Path) -> Option<()> {
    if !dir.symlink_metadata().ok()?.is_dir() {
        return None;
    }
    let short = dir.join("adsp.b24").try_exists().ok()?;
    if short == dir.join("adsp.b25").try_exists().ok()? {
        return None;
    }
    let mut total = 0;
    let mut rows = String::new();
    for line in ORDER.lines() {
        let mut name = line.split_ascii_whitespace().nth(2)?;
        if short && name == "adsp.b25" {
            name = "adsp.b24";
        }
        let source = dir.join(name);
        let m = source.symlink_metadata().ok()?;
        if !m.is_file() || !(1..=25914870).contains(&m.len()) {
            return None;
        }
        total += m.len() as usize;
        if total > 25914870 {
            return None;
        }
        let bytes = fs::read(source).ok()?;
        if bytes.len() as u64 != m.len() {
            return None;
        }
        rows.push_str(&format!("{} {} {name}\n", digest(&bytes)?, bytes.len()));
        fs::write(stage.join(name), bytes).ok()?;
    }
    allowed(&rows, total, short).then_some(())
}
pub(super) fn start(root: &Path) {
    let stage = Path::new("/lib/firmware/.adsp");
    let ready = Path::new("/lib/firmware/updates");
    let ok = fs::create_dir(stage).is_ok()
        && collect(&root.join("usr/lib/firmware"), stage).is_some()
        && !ready.exists()
        && fs::rename(stage, ready).is_ok();
    if !ok {
        let _ = fs::remove_dir_all(stage);
    }
    let loaded = ok && crate::run("/bin/modprobe", &["qcom_q6v5_pas"]);
    crate::recovery_log::note(&format!("ADSP firmware verified={ok} PAS loaded={loaded}"));
}
#[test]
fn full_adsp_set_only() {
    assert_eq!(PROFILES.len(), 7);
    assert!(allowed(ORDER, 25829350, false));
    assert!(!allowed(ORDER, 25829350, true));
    assert!(!allowed(ORDER, 25829349, false));
    assert!(!allowed(&ORDER.replace("b00", "b01"), 25829350, false));
    assert!(!allowed(ORDER.lines().last().unwrap(), 25829350, false));
}

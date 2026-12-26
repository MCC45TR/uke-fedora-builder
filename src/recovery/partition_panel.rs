// SPDX-License-Identifier: MIT
//! Geometry and operations for the local disk view. The console and touch UI
//! share the validated GPT parser, undo ledger and exclusive writer.
use super::*;
use std::ffi::{c_char, CStr};
fn extents(d: &Disk, g: &Gpt, writable: bool) -> Result<String> {
    let mut rows = format!(
        "{} {} {} {}\n",
        d.bytes,
        d.sector,
        u8::from(writable),
        d.seq
    );
    let mut cursor = g.first();
    let unit = MIB / d.sector;
    let gap = |r: &mut String, start: u64, end: u64| {
        if start < end {
            let a = start.div_ceil(unit);
            r.push_str(&format!(
                "0 {start} {} {a} {} -\n",
                end - 1,
                (end / unit).saturating_sub(a)
            ));
        }
    };
    for p in g.parts(d)? {
        gap(&mut rows, cursor, p.first);
        let label: String = p
            .name
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || "_+-.".contains(c) {
                    c
                } else {
                    '_'
                }
            })
            .collect();
        rows.push_str(&format!(
            "{} {} {} {} {} {}\n",
            p.index,
            p.first,
            p.last,
            p.first / unit,
            (p.last + 1 - p.first) / unit,
            if label.is_empty() { "-" } else { &label }
        ));
        cursor = p.last + 1;
    }
    gap(&mut rows, cursor, g.last() + 1);
    Ok(rows)
}
fn command(b: &mut crate::Backend, input: &str, apply: bool) -> Result<String> {
    check(
        std::process::id() == 1
            && crate::repair::local_allowed()
            && b.touched
            && b.authenticated()
            && !b.guest_active
            && !b.users.is_empty()
            && !b.layout_frozen
            && !b.file_usb
            && !b.media_requested
            && !b.sharing
            && !b.network_active
            && b.serial.is_none()
            && !b.provision_media
            && b.fs_job.is_none()
            && b.detached.is_none(),
        "Close transfers, network and serial first",
    )?;
    let tokens: Vec<_> = input.split_ascii_whitespace().collect();
    match tokens.as_slice() {
        ["list"] if !apply => list(),
        ["view", node] if !apply => {
            let d = Disk::identify(node)?;
            let f = d.open(false, false)?;
            extents(&d, &Gpt::read(&f, &d)?, d.removable()?)
        }
        ["create", node, _, _] | ["delete", node, _] => {
            check(Disk::identify(node)?.removable()?, "Read-only disk")?;
            let mut cmd = vec!["partition"];
            cmd.extend(tokens);
            if apply {
                cmd.push("CONFIRM");
                run(&cmd, true)
            } else {
                cmd.push("--dry-run");
                run(&cmd, false)?;
                *cmd.last_mut().unwrap() = "CONFIRM";
                review(&cmd)
            }
        }
        ["backup-gpt" | "compare" | "align-check", _] if !apply => {
            let mut cmd = vec!["partition"];
            cmd.extend(tokens);
            inspection::run(&cmd, &mut b.control.tools.gpt)
        }
        _ => Err(io::ErrorKind::InvalidInput.into()),
    }
}
#[no_mangle]
extern "C" fn recovery_disk_panel(
    b: &mut crate::Backend,
    input: *const c_char,
    apply: bool,
    output: *mut u8,
    cap: usize,
) -> i32 {
    if input.is_null() || output.is_null() || cap == 0 {
        return -1;
    }
    let result = unsafe { CStr::from_ptr(input) }
        .to_str()
        .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))
        .and_then(|s| command(b, s, apply));
    let (code, text) = match result {
        Ok(s) => (0, s),
        Err(e) => (1, e.to_string()),
    };
    if text.len() >= cap {
        return -1;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(text.as_ptr(), output, text.len());
        *output.add(text.len()) = 0;
    }
    code
}
#[test]
fn geometry_covers_usable_lbas_without_overlap() {
    for sector in [512, 4096] {
        let (_f, d, mut g) = super::tests::image(sector);
        g.create(&d, 16, 8).unwrap();
        let result = extents(&d, &g, true).unwrap();
        let mut pos = g.first();
        for row in result.lines().skip(1) {
            let f: Vec<_> = row.split_whitespace().collect();
            assert_eq!(number(f[1]).unwrap(), pos);
            pos = number(f[2]).unwrap() + 1;
            if f[0] == "0" {
                assert!(
                    (number(f[3]).unwrap() + number(f[4]).unwrap()) * (MIB / sector) <= pos
                        || f[4] == "0"
                );
            }
        }
        assert_eq!(pos, g.last() + 1);
    }
}

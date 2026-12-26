// SPDX-License-Identifier: MIT
//! Geometry and operations for the local disk view. The console and touch UI
//! share the validated GPT parser, undo ledger and exclusive writer.
use super::*;
use std::ffi::{c_char, CStr};
struct View {
    disk: Disk,
    table: Gpt,
    activity: [u64; 4],
}
struct Panel {
    view: Option<View>,
    review: Option<Plan>,
    job: Option<format_usb::Job>,
}
static PANEL: Mutex<Panel> = Mutex::new(Panel {
    view: None,
    review: None,
    job: None,
});

fn extents(d: &Disk, g: &Gpt, writable: bool, undo: Option<&Plan>) -> Result<String> {
    let mut rows = format!(
        "{} {} {} {} {}\n",
        d.bytes,
        d.sector,
        u8::from(writable),
        d.seq,
        undo.map_or(0, |p| p.index)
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
    let parts = g.parts(d)?;
    for (i, p) in parts.iter().enumerate() {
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
        let editable = writable && g.editable(p);
        let end = parts.get(i + 1).map_or(g.last() + 1, |next| next.first);
        let limit = if editable && p.first % unit == 0 {
            (end - p.first) / unit
        } else {
            0
        };
        let format = editable
            && format_usb::fits((p.last - p.first + 1) * d.sector)
            && undo.is_some_and(|old| matches!(old.edit, Edit::Create(..)) && old.index == p.index);
        rows.push_str(&format!(
            "{} {} {} {} {} {} {} {} {}\n",
            p.index,
            p.first,
            p.last,
            p.first / unit,
            (p.last + 1 - p.first) / unit,
            if label.is_empty() { "-" } else { &label },
            u8::from(editable),
            limit,
            u8::from(format)
        ));
        cursor = p.last + 1;
    }
    gap(&mut rows, cursor, g.last() + 1);
    Ok(rows)
}
fn edit_command<'a>(tokens: &[&'a str]) -> Result<(&'a str, Edit)> {
    match tokens {
        ["create", n, s, l] => Ok((n, Edit::Create(number(s)?, number(l)?))),
        ["remove", n, i] => Ok((n, Edit::Remove(number(i)?))),
        ["grow", n, i, m] => Ok((n, Edit::Grow(number(i)?, number(m)?))),
        ["rename", n, i, name] => Ok((n, Edit::Rename(number(i)?, (*name).into()))),
        ["ext4", n, i] => Ok((n, Edit::Ext4(number(i)?))),
        ["undo", n] => Ok((n, Edit::Undo)),
        _ => Err(io::ErrorKind::InvalidInput.into()),
    }
}
fn edit(panel: &mut Panel, tokens: &[&str], apply: bool) -> Result<String> {
    let pending = panel.review.take();
    let (node, edit) = edit_command(tokens)?;
    let mut session = SESSION.try_lock().map_err(|_| io::ErrorKind::WouldBlock)?;
    let view = panel
        .view
        .as_ref()
        .ok_or_else(|| io::Error::other("Refresh disk first"))?;
    let d = Disk::identify(node)?;
    check(
        d == view.disk && d.removable()? && d.activity()? == view.activity,
        "USB changed. Refresh disk",
    )?;
    power()?;
    let verify = |file: &File| -> Result<()> {
        d.kernel_map(&view.table)?;
        check(
            Gpt::read(file, &d)? == view.table && d.activity()? == view.activity,
            "USB changed. Refresh disk",
        )
    };
    if !apply {
        let file = d.open(true, false)?;
        verify(&file)?;
        let mut plan = Plan::make(
            d,
            view.table.clone(),
            edit,
            view.activity,
            session.undo.as_ref(),
        )?;
        plan.reviewed = true;
        let report = plan.summary();
        panel.review = Some(plan);
        return Ok(report);
    }
    let plan = pending.ok_or_else(|| io::Error::other("Review this edit first"))?;
    check(
        plan.reviewed && (2..45).contains(&plan.created.elapsed().as_secs()),
        "Confirmation expired",
    )?;
    plan.matches(&d, &edit, d.activity()?)?;
    let file = d.open(true, true)?;
    verify(&file)?;
    check(
        plan.before == view.table,
        "Preview no longer matches the view",
    )?;
    panel.view = None;
    session.pending = None;
    if matches!(edit, Edit::Ext4(_)) {
        panel.job = Some(format_usb::Job::start(file, plan)?);
        session.undo = None;
        return Ok("started".into());
    }
    commit(&mut session, plan, &file)
}
fn command(b: &mut crate::Backend, input: &str, apply: bool) -> Result<String> {
    let mut panel = PANEL.try_lock().map_err(|_| io::ErrorKind::WouldBlock)?;
    if input == "format-status" && !apply && std::process::id() == 1 {
        // Keep the progress screen responsive even when the session locks.
        return format_usb::Job::poll(&mut panel.job);
    }
    check(
        std::process::id() == 1
            && panel.job.is_none()
            && crate::repair::local_allowed()
            && b.touched
            && b.authenticated()
            && !b.guest_active
            && !b.users.is_empty()
            && !b.layout_frozen
            && !b.file_usb
            && !b.media_requested
            && !b.sharing
            && !b.repair_active
            && !b.network_active
            && b.serial.is_none()
            && !b.provision_media
            && b.fs_job.is_none()
            && b.detached.is_none(),
        "Close transfers, network and serial first",
    )?;
    let tokens: Vec<_> = input.split_ascii_whitespace().collect();
    if !apply {
        panel.review = None;
    }
    match tokens.as_slice() {
        ["list"] if !apply => {
            panel.view = None;
            list()
        }
        ["view", node] if !apply => {
            panel.view = None;
            let session = SESSION.try_lock().map_err(|_| io::ErrorKind::WouldBlock)?;
            let d = Disk::identify(node)?;
            let f = d.open(false, false)?;
            let g = Gpt::read(&f, &d)?;
            if d.removable()? {
                if let Ok(activity) = d.activity() {
                    let undo = session
                        .undo
                        .as_ref()
                        .filter(|p| p.unchanged(&d, &g, activity));
                    let result = extents(&d, &g, true, undo)?;
                    panel.view = Some(View {
                        disk: d,
                        table: g,
                        activity,
                    });
                    return Ok(result);
                }
            }
            extents(&d, &g, false, None)
        }
        ["backup-gpt" | "compare" | "align-check", _] if !apply => {
            let mut cmd = vec!["partition"];
            cmd.extend(tokens);
            inspection::run(&cmd, &mut b.control.tools.gpt)
        }
        _ => edit(&mut panel, &tokens, apply),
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
        let result = extents(&d, &g, true, None).unwrap();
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

#[cfg(test)]
mod tests {
    use super::super::tests::{image, save};
    use super::*;

    #[test]
    fn local_edits_revert_byte_exactly_without_touching_contents() {
        for sector in [512, 4096] {
            let (f, d, mut original) = image(sector);
            original.create(&d, 2, 3).unwrap();
            original.create(&d, 12, 2).unwrap();
            save(&f, &d, &original);
            for pos in [2, 6, 12] {
                f.write_all_at(b"preserved", pos * MIB).unwrap();
            }
            for edit in [
                Edit::Remove(1),
                Edit::Grow(1, 10),
                Edit::Rename(1, "Lab_USB-2".into()),
            ] {
                let plan =
                    Plan::make(d.clone(), original.clone(), edit.clone(), [0; 4], None).unwrap();
                assert!(plan.edit.reversible());
                assert_eq!(plan.index, 1);
                plan.write(&f).unwrap();
                let g = Gpt::read(&f, &d).unwrap();
                assert_eq!(g, plan.after);
                assert_eq!(&g.entries[128..], &original.entries[128..]);
                let parts = g.parts(&d).unwrap();
                match edit {
                    Edit::Remove(_) => assert_eq!(parts.len(), 1),
                    Edit::Grow(..) => assert_eq!((parts[0].last + 1) * sector, 12 * MIB),
                    Edit::Rename(..) => assert_eq!(parts[0].name, "Lab_USB-2"),
                    _ => unreachable!(),
                }
                assert!(Plan::make(d.clone(), g.clone(), Edit::Undo, [0; 4], None).is_err());
                assert!(Plan::make(d.clone(), g.clone(), Edit::Undo, [1; 4], Some(&plan)).is_err());
                assert!(
                    Plan::make(d.clone(), g.clone(), Edit::Delete(1), [0; 4], Some(&plan)).is_err()
                );
                let mut swapped = d.clone();
                swapped.seq += 1;
                assert!(Plan::make(swapped, g.clone(), Edit::Undo, [0; 4], Some(&plan)).is_err());
                let undo = Plan::make(d.clone(), g, Edit::Undo, [0; 4], Some(&plan)).unwrap();
                undo.write(&f).unwrap();
                assert_eq!(Gpt::read(&f, &d).unwrap(), original);
                for pos in [2, 6, 12] {
                    assert_eq!(read_at(&f, pos * MIB, 9).unwrap(), b"preserved");
                }
            }
        }
    }

    #[test]
    fn local_edits_reject_protection_collisions_and_remote_arguments() {
        let (_, d, mut g) = image(4096);
        g.create(&d, 1, 4).unwrap();
        g.create(&d, 9, 3).unwrap();
        let rejects = |g: &Gpt, edit| Plan::make(d.clone(), g.clone(), edit, [0; 4], None).is_err();
        for size in [0, 1, 4, 9, 32, u64::MAX] {
            assert!(rejects(&g, Edit::Grow(1, size)));
        }
        for bad in [
            "",
            "UkeData",
            "a/b",
            "\n",
            "a b",
            "USB\0",
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        ] {
            assert!(rejects(&g, Edit::Rename(1, bad.into())));
        }
        for n in [0, 3, u64::MAX] {
            assert!(rejects(&g, Edit::Remove(n)));
        }
        let rows = extents(&d, &g, true, None).unwrap();
        assert!(rows.lines().any(|l| l.ends_with("UkeData 1 8 0")));
        for offset in [0, 48, 55] {
            let mut locked = g.clone();
            locked.entries[offset] ^= 1;
            locked.update_crc();
            assert!(rejects(&locked, Edit::Grow(1, 5)));
            assert!(rejects(&locked, Edit::Rename(1, "foo".into())));
            assert!(rejects(&locked, Edit::Remove(1)));
            assert!(extents(&d, &locked, true, None)
                .unwrap()
                .lines()
                .any(|l| l.ends_with("UkeData 0 0 0")));
        }
        for cmd in [
            "remove /dev/sdz 1",
            "grow /dev/sdz 1 5",
            "ext4 /dev/sdz 1",
            "undo /dev/sdz",
            "rename /dev/sdz 1 USB",
        ] {
            let mut tokens = cmd.split_whitespace().collect::<Vec<_>>();
            assert!(edit_command(&tokens).is_ok());
            tokens.insert(0, "partition");
            assert!(Edit::parse(&tokens).is_err());
        }
    }
}

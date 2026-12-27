// SPDX-License-Identifier: MIT
//! Online installation preflight in the authenticated network namespace.
use std::{
    io,
    process::{Command, Stdio},
};

const LIMITS: [u8; 12] = [2, 2, 3, 3, 99, 13, 13, 4, 3, 5, 2, 5];
const FEDORA: &str = "https://mirrors.fedoraproject.org/metalink?repo=rawhide&arch=aarch64";
const COPR:[&str;2]=[
    "https://download.copr.fedorainfracloud.org/results/mcc45tr/uke-linux/fedora-rawhide-aarch64/repodata/repomd.xml",
    "https://download.copr.fedorainfracloud.org/results/mcc45tr/uke-linux-dev/fedora-rawhide-aarch64/repodata/repomd.xml"
];
fn profile(arg: &str) -> Result<[u8; 12], &'static str> {
    let mut p = arg.split(' ');
    if p.next() != Some("v1") {
        return Err("E_PROFILE");
    }
    let mut v = [0; 12];
    for (i, max) in LIMITS.iter().enumerate() {
        let s = p.next().ok_or("E_PROFILE")?;
        let n = s.parse::<u8>().map_err(|_| "E_PROFILE")?;
        if n >= *max || n.to_string() != s {
            return Err("E_PROFILE");
        }
        v[i] = n;
    }
    if p.next().is_some() {
        return Err("E_PROFILE");
    }
    if v[0] == 1 {
        return Err(if v[1] == 1 { "E_CHANNEL" } else { "E_RELEASE" });
    }
    if v[8] == 2 {
        return Err("E_AB");
    }
    if v[9] == 4 {
        return Err("E_ZFS");
    }
    if v[10] != 0 {
        return Err("E_LUKS");
    }
    Ok(v)
}
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
struct Kernel(u32, u32, u32, u32);
fn version(base: &str, rpm: &str) -> Option<Kernel> {
    let mut fields = base.split('.');
    let k = Kernel(
        fields.next()?.parse().ok()?,
        fields.next()?.parse().ok()?,
        fields.next()?.parse().ok()?,
        rpm.parse().ok()?,
    );
    fields.next().is_none().then_some(k)
}
fn current() -> Option<Kernel> {
    let release = crate::read("/proc/sys/kernel/osrelease");
    let mut r = release.split('-');
    version(r.next()?, r.next()?)
}
// Untrusted repository metadata can warn of a downgrade. It cannot grant
// permission to install an RPM or override signature checks.
fn candidate(index: &str) -> Option<Kernel> {
    let mut best = None;
    for pkg in index.split("<package type=\"rpm\">").skip(1) {
        let data = pkg.split_once("</package>")?.0;
        let mut rows = data.lines().map(str::trim).filter(|l| !l.is_empty());
        if !matches!(
            rows.next()?,
            "<name>senemos-uke-linux-kernel-mainline-dev-core</name>"
                | "<name>senemos-uke-linux-kernel-mainline-core</name>"
        ) || rows.next()? != "<arch>aarch64</arch>"
        {
            continue;
        }
        let (base, rpm) = rows
            .next()?
            .strip_prefix("<version epoch=\"0\" ver=\"")?
            .split_once("\" rel=\"")?;
        let k = version(base, rpm.strip_suffix(".fc46\"/>")?)?;
        best = best.max(Some(k));
    }
    best
}
fn available(url: &str) -> Option<(Kernel, String)> {
    let xml = String::from_utf8(fetch(url)?).ok()?;
    let primary = xml
        .split_once("<data type=\"primary\">")?
        .1
        .split_once("</data>")?
        .0;
    let digest = primary
        .split_once("<checksum type=\"sha256\">")?
        .1
        .split_once("</checksum>")?
        .0;
    if digest.len() != 64 || !digest.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let path = format!("{digest}-primary.xml.gz");
    if !primary.contains(&format!("href=\"repodata/{path}\"")) {
        return None;
    }
    let bytes = fetch(&format!("{}{path}", url.strip_suffix("repomd.xml")?))?;
    if crate::adsp::digest(&bytes)? != digest {
        return None;
    }
    let xml = crate::files::gzip(&bytes, 16 << 20, false).ok()?;
    let index = String::from_utf8(xml).ok()?;
    Some((candidate(&index)?, index))
}
#[test]
fn forward_only() {
    assert!(version("7.4.0", "20") < version("7.4.0", "26"));
    assert!(version("7.3.9", "72") < version("7.4.0", "26"));
    assert_eq!(version("7.4.0", "99999999999"), None);
    assert_eq!(
        candidate("<package type=\"rpm\"><name>other</name></package>"),
        None
    );
}
fn fetch(url: &str) -> Option<Vec<u8>> {
    Command::new("/usr/bin/curl")
        .env_clear()
        .args([
            "-qfsSL",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--max-redirs",
            "3",
            "--connect-timeout",
            "5",
            "--max-time",
            "15",
            "--max-filesize",
            "1048576",
            url,
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|o| o.status.success() && o.stdout.len() <= 1048576)
        .map(|o| o.stdout)
}
fn reachable(url: &str, marker: &str) -> bool {
    fetch(url).is_some_and(|o| {
        let text = String::from_utf8_lossy(&o);
        text.contains(marker) && text.contains("sha256")
    })
}
pub fn check(arg: &str, mut progress: impl FnMut(&str) -> io::Result<()>) -> io::Result<String> {
    let v = match profile(arg) {
        Ok(v) => v,
        Err(e) => return Ok(e.into()),
    };
    let requested = packages(&v);
    progress(&format!("1 {}", requested.len()))?;
    if crate::wifi::address().is_err() {
        return Ok("E_NETWORK".into());
    }
    progress("2")?;
    if !reachable(FEDORA, "<metalink") {
        return Ok("E_FEDORA".into());
    }
    progress("3")?;
    let Some((next, index)) = available(COPR[v[1] as usize]) else {
        return Ok("E_COPR".into());
    };
    progress("4")?;
    let Some(now) = current() else {
        return Ok("E_VERSION".into());
    };
    if next < now {
        return Ok(format!(
            "E_OLDER {}.{}.{}-{} < {}.{}.{}-{}",
            next.0, next.1, next.2, next.3, now.0, now.1, now.2, now.3
        ));
    }
    if let Some(name) = missing(&index, &requested) {
        return Ok(format!("E_PACKAGE {name}"));
    }
    progress("5")?;
    // This namespace runs from the target Fedora root. Never format it or
    // infer an unused UFS device from a missing path inside the chroot.
    Ok("E_ROOT_ACTIVE".into())
}

#[test]
fn restrict_online_profile() {
    let base = "v1 0 0 0 0 0 0 0 0 0 0 0 0";
    assert_eq!(profile(base), Ok([0; 12]));
    for input in [
        "",
        "v1 /dev/sda",
        "v1 0 0 0 0 0 0 0 0 3 0 0 0",
        "v1 0 0 0 0 0 0 0 0 0 0 0 0 x",
    ] {
        assert_eq!(profile(input), Err("E_PROFILE"));
    }
    for (k, n, code) in [
        (0, 1, "E_RELEASE"),
        (8, 2, "E_AB"),
        (9, 4, "E_ZFS"),
        (10, 1, "E_LUKS"),
    ] {
        let mut fields = base.split(' ').map(str::to_string).collect::<Vec<_>>();
        fields[k + 1] = n.to_string();
        assert_eq!(profile(&fields.join(" ")), Err(code));
    }
}
#[test]
#[ignore = "requires access to Fedora and COPR"]
fn repository_check() {
    assert!(reachable(FEDORA, "<metalink"));
    for url in COPR {
        let (k, index) = available(url).unwrap();
        for i in 0..3 {
            let mut v = [0; 12];
            v[2] = i;
            println!("{k:?} {i} {:?}", missing(&index, &packages(&v)));
        }
    }
}

fn compare_zip(installed: Option<Kernel>, release: &str) -> i32 {
    let mut fields = release.splitn(3, '-');
    let parsed = version(
        fields.next().unwrap_or_default(),
        fields.next().unwrap_or_default(),
    );
    match (installed, parsed, fields.next()) {
        (Some(live), Some(zip), Some("senemos" | "senemos-development" | "unstable")) => {
            i32::from(zip < live)
        }
        _ => 2,
    }
}
pub(crate) fn zip_compatibility(release: &str) -> i32 {
    compare_zip(current(), release)
}
#[test]
fn zip_fails_closed() {
    let live = version("7.4.0", "27");
    assert_eq!(compare_zip(live, "7.4.0-20-senemos-development"), 1);
    assert_eq!(compare_zip(live, "7.3.9-72-senemos"), 1);
    assert_eq!(compare_zip(live, "7.4.0-27-senemos-development"), 0);
    assert_eq!(compare_zip(live, "7.4.0-28-senemos-development"), 0);
    assert_eq!(compare_zip(live, "7.4.0-28-untrusted"), 2);
    assert_eq!(compare_zip(None, "7.4.0-28-senemos-development"), 2);
}

#[path = "online_packages.rs"]
mod lists;

fn packages(v: &[u8; 12]) -> Vec<&'static str> {
    let mut list = lists::PACKAGES[v[2] as usize]
        .split_ascii_whitespace()
        .collect::<Vec<_>>();
    match v[3] {
        1 => list.push("fish"),
        2 => list.push("zsh"),
        _ => (),
    }
    list
}

fn missing(index: &str, requested: &[&'static str]) -> Option<&'static str> {
    let mut found = std::collections::BTreeSet::new();
    for pkg in index.split("<package type=\"rpm\">").skip(1) {
        let mut rows = pkg.lines().map(str::trim).filter(|l| !l.is_empty());
        if let (Some(name), Some("<arch>aarch64</arch>" | "<arch>noarch</arch>")) =
            (rows.next(), rows.next())
        {
            if let Some(n) = name
                .strip_prefix("<name>")
                .and_then(|s| s.strip_suffix("</name>"))
            {
                found.insert(n);
                if let Some((_, tail)) = pkg.split_once("<rpm:provides>") {
                    if let Some((entries, _)) = tail.split_once("</rpm:provides>") {
                        for entry in entries.split("<rpm:entry name=\"").skip(1) {
                            if let Some((name, _)) = entry.split_once('"') {
                                if name.starts_with("uke-") {
                                    found.insert(name);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    requested
        .iter()
        .copied()
        .find(|p| p.starts_with("uke-") && !found.contains(p))
}

#[test]
fn image_profiles() {
    let mut v = [0u8; 12];
    for (i, desktop) in ["plasma-setup", "gnome-initial-setup", "plasma-mobile"]
        .iter()
        .enumerate()
    {
        v[2] = i as u8;
        for (n, shell) in ["bash", "fish", "zsh"].iter().enumerate() {
            v[3] = n as u8;
            let list = packages(&v);
            assert!(list.contains(desktop) && list.contains(shell));
            assert!(list.contains(&"uke-firmware-303040"));
            assert_eq!(list.contains(&"uke-control-gui-gtk"), i == 1);
            assert_eq!(list.contains(&"uke-control-gui-qt"), i != 1);
            assert!(!list.contains(&"uke-local-touch-data"));
        }
    }
    let index = "<package type=\"rpm\">\n<name>uke-test</name>\n<arch>noarch</arch>\n</package>";
    assert_eq!(missing(index, &["bash", "uke-test"]), None);
    let alias = index.replace(
        "</package>",
        "<rpm:provides><rpm:entry name=\"uke-alias\"/></rpm:provides></package>",
    );
    assert_eq!(missing(&alias, &["uke-alias"]), None);
    assert_eq!(missing(index, &["uke-absent"]), Some("uke-absent"));
}

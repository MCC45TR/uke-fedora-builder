// SPDX-License-Identifier: MIT
//! The signed Fedora RPM and raw OEM partitions have separate trust and activation paths.
use std::{
    fs::{self, File},
    io::{self, Read, Write},
    os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt},
    path::Path,
    process::{Command, Stdio},
};
const NAME: &str = "uke-firmware-303040";
const TOP: &str = "/var/lib/uke-recovery";
const FILE: &str = "/var/lib/uke-recovery/firmware.rpm";
const IMAGES: &str = include_str!("global-304.sha256");
const TRUST: [&str; 2] = [
    "30dfb81a724ce0762f9df77f844a293e5068fafe",
    "67f63efd4602a9fc1d506c9f323c18871901f98c",
];
fn need(ok: bool, what: &str) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::Error::other(what))
    }
}
fn tool(name: &str) -> Command {
    let mut c = Command::new(format!("/usr/bin/{name}"));
    c.env_clear()
        .env("LC_ALL", "C")
        .env("PATH", "/usr/bin:/usr/sbin")
        .stdin(Stdio::null());
    c
}
fn query(bin: &str, args: &[&str]) -> io::Result<String> {
    let o = tool(bin).args(args).output()?;
    need(o.status.success(), bin)?;
    String::from_utf8(o.stdout).map_err(|_| io::Error::other("Invalid output"))
}
fn available(ok: bool, reason: &'static str) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::Error::new(io::ErrorKind::WouldBlock, reason))
    }
}
pub(super) fn guards() -> io::Result<()> {
    available(
        super::battery() >= 36
            && super::read("/sys/class/power_supply/qcom-battmgr-bat/health") == "Good"
            && super::fedora::dry(),
        "Charge protection or power check failed",
    )?;
    available(
        !Path::new("/system-update").is_symlink()
            && !Path::new("/etc/system-update").is_symlink()
            && !Path::new(TOP).join("request").try_exists()?,
        "Another offline transaction is pending",
    )?;
    let state = query("ukectl", &["update", "status", "--json"])?;
    let mut check=tool("jq").args(["-e",r#".issues==[] and .kernel_approval.phase=="stable" and .kernel_approval.running_kernel_approved and .kernel_approval.accepted_kernel_verified and .current_slot==.next_boot_slot and .current_slot==.gpt_selected_slot and .update_policy.automatic_fallback and (.current_slot as $running | any(.slots[]; .slot!=$running and .bootable and .boot_successful))"#])
        .stdin(Stdio::piped()).stdout(Stdio::null()).spawn()?;
    check.stdin.take().unwrap().write_all(state.as_bytes())?;
    match check.wait()?.code() {
        Some(0) => (),
        Some(1) => available(false, "Kernel or rollback state is not ready")?,
        _ => return Err(io::Error::other("Invalid kernel status response")),
    }
    need(
        unsafe { super::storage(3) } > 4 * 1024 * 1024 * 1024,
        "Insufficient installation reserve",
    )?;
    query("rpm", &["-V", "--noconfig", "uke-recoveryctl"])?;
    Ok(())
}
fn signature(result: &str) -> bool {
    result
        .lines()
        .any(|s| s.trim() == "Payload SHA256 digest: OK")
        && result.lines().any(|s| {
            s.contains("signature")
                && TRUST
                    .iter()
                    .any(|k| s.to_ascii_lowercase().ends_with(&format!("{k}: ok")))
        })
}
fn package(path: &str) -> io::Result<(String, String)> {
    let meta = fs::symlink_metadata(path)?;
    need(
        meta.is_file()
            && meta.uid() == 0
            && meta.nlink() == 1
            && meta.mode() & 0o022 == 0
            && (1..256 * 1024 * 1024).contains(&meta.len()),
        "Unsafe RPM",
    )?;
    need(
        signature(&query("rpmkeys", &["-Kv", path])?),
        "Expected signed Uke RPM",
    )?;
    let nevra = query("rpm", &["-qp", "--qf", "%{NEVRA}", path])?;
    need(
        query("rpm", &["-qp", "--qf", "%{NAME} %{ARCH}", path])? == format!("{NAME} aarch64")
            && nevra
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".:-_".contains(&b)),
        "Unexpected firmware RPM",
    )?;
    let digest = super::reset::digest(Path::new(path))?;
    Ok((nevra, digest))
}
fn dnf() -> Command {
    let mut c = tool("dnf5");
    c.args([
        "--disable-repo=*",
        "--setopt=localpkg_gpgcheck=1",
        "--setopt=install_weak_deps=False",
        "--setopt=keepcache=False",
        "upgrade",
        FILE,
    ]);
    c
}
fn preview() -> io::Result<()> {
    let o = dnf().arg("--assumeno").output()?;
    let text = String::from_utf8_lossy(&o.stdout).to_string() + &String::from_utf8_lossy(&o.stderr);
    need(
        o.status.code() == Some(1) && scoped(&text),
        "Expected a single signed firmware upgrade",
    )
}
fn scoped(s: &str) -> bool {
    let mut rows = s
        .lines()
        .filter(|l| l.contains("@commandline") && !l.trim_start().starts_with("replacing "));
    let Some(row) = rows.next() else { return false };
    let groups: Vec<_> = s
        .lines()
        .map(str::trim)
        .filter(|l| l.ends_with("package") || l.ends_with("packages"))
        .map(|l| l.split_whitespace().collect::<Vec<_>>())
        .collect();
    rows.next().is_none()
        && row.split_whitespace().next() == Some(NAME)
        && s.lines()
            .filter(|l| l.trim_start().starts_with("replacing "))
            .count()
            == 1
        && s.lines()
            .any(|l| l.split_whitespace().take(2).eq(["replacing", NAME]))
        && groups
            == [
                ["Upgrading:", "1", "package"],
                ["Replacing:", "1", "package"],
            ]
}
pub fn stage(dir: &Path, boot: &str) -> io::Result<()> {
    guards()?;
    need(
        tool("systemctl")
            .args(["is-active", "--quiet", "graphical.target"])
            .status()?
            .success(),
        "Graphical system not ready",
    )?;
    let marker = dir.join("firmware-request");
    need(
        !marker.try_exists()? && !Path::new(FILE).try_exists()?,
        "Review previous firmware transaction",
    )?;
    let old = query("rpm", &["-q", "--qf", "%{NEVRA}", NAME])?;
    query("rpm", &["-V", "--noconfig", NAME])?;
    let download = dir.join("download");
    fs::create_dir(&download)?;
    fs::set_permissions(&download, fs::Permissions::from_mode(0o700))?;
    let result = (|| {
        need(
            tool("dnf5")
                .args([
                    "--assumeyes",
                    "--setopt=install_weak_deps=False",
                    "upgrade",
                    "--destdir=/var/lib/uke-recovery/download",
                    NAME,
                ])
                .status()?
                .success(),
            "DNF download failed",
        )?;
        let items = fs::read_dir(&download)?.collect::<Result<Vec<_>, _>>()?;
        if items.is_empty() {
            println!("No newer firmware");
            return Ok(());
        }
        need(items.len() == 1, "Unexpected additional RPMs")?;
        let path = items[0].path();
        let (new, hash) = package(path.to_str().unwrap_or(""))?;
        need(old != new, "No upgrade")?;
        File::open(&path)?.sync_all()?;
        fs::rename(path, FILE)?;
        preview()?;
        guards()?;
        super::deploy::atomic(&marker, format!("{boot} {old} {new} {hash}\n").as_bytes())?;
        if !tool("systemctl")
            .arg("reboot")
            .status()
            .is_ok_and(|s| s.success())
        {
            fs::remove_file(&marker)?;
            return Err(io::Error::other("Reboot refused"));
        }
        Ok(())
    })();
    let _ = fs::remove_dir_all(download);
    if result.is_err() && !marker.exists() {
        let _ = fs::remove_file(FILE);
    }
    result
}
pub fn apply(dir: &Path, boot: &str) -> io::Result<()> {
    need(
        super::read("/proc/self/cgroup").ends_with("/system.slice/uke-recovery-firmware.service"),
        "Offline service required",
    )?;
    let marker = dir.join("firmware-request");
    let request = fs::read_to_string(&marker)?;
    let fields: Vec<_> = request.split_whitespace().collect();
    need(
        fields.len() == 4 && fields[0] != boot,
        "Invalid firmware request",
    )?;
    fs::rename(&marker, dir.join("firmware-attempt"))?;
    File::open(dir)?.sync_all()?;
    guards()?;
    let (new, hash) = package(FILE)?;
    need(
        new == fields[2]
            && hash == fields[3]
            && query("rpm", &["-q", "--qf", "%{NEVRA}", NAME])? == fields[1],
        "Firmware request changed",
    )?;
    preview()?;
    need(
        dnf().arg("--assumeyes").status()?.success(),
        "DNF upgrade failed",
    )?;
    need(
        query("rpm", &["-q", "--qf", "%{NEVRA}", NAME])? == new,
        "Unexpected installed version",
    )?;
    query("rpm", &["-V", "--noconfig", NAME])?;
    fs::rename(dir.join("firmware-attempt"), dir.join("firmware-completed"))?;
    fs::remove_file(FILE)?;
    File::open(dir)?.sync_all()?;
    need(
        tool("systemctl")
            .args(["--no-block", "reboot"])
            .status()?
            .success(),
        "Reboot refused",
    )
}
// A match covers the bytes supplied by the image, not trailing partition padding.
// The reference does not convey installation authority.
pub fn audit() -> io::Result<()> {
    for row in IMAGES.lines() {
        let fields: Vec<_> = row.split_whitespace().collect();
        let len = fields[1]
            .parse::<u64>()
            .map_err(|_| io::Error::other("Invalid image length"))?;
        for slot in ["a", "b"] {
            let label = format!("{}_{slot}", fields[0]);
            let path = format!("/dev/disk/by-partlabel/{label}");
            let block = File::open(&path)?;
            need(
                block.metadata()?.file_type().is_block_device()
                    && query("lsblk", &["-dnro", "PARTLABEL", &path])?.trim() == label,
                "Invalid partition",
            )?;
            let mut child = tool("sha256sum")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()?;
            let count = io::copy(&mut block.take(len), &mut child.stdin.take().unwrap())?;
            let out = child.wait_with_output()?;
            need(
                count == len && out.status.success(),
                "Incomplete partition read",
            )?;
            let equal = String::from_utf8_lossy(&out.stdout)
                .split_whitespace()
                .next()
                == Some(fields[2]);
            println!("{label} {}", if equal { "match" } else { "different" });
        }
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_firmware() {
        let s=" uke-firmware-303040 aarch64 0:1 @commandline 1 MiB\n replacing uke-firmware-303040 0:0\n Upgrading:  1 package\n Replacing: 1 package";
        assert!(scoped(s));
        let local = s.replace("0:0", "aarch64 0:0 @commandline 16 MiB");
        assert!(scoped(&local));
        assert!(!scoped(&format!(
            "{local}\n unrelated aarch64 0:1 @commandline 7 MiB"
        )));
        assert!(!scoped(
            &local.replace("replacing uke-firmware-303040", "replacing other")
        ));
        assert!(!scoped(&format!("{s}\n Installing: 1 package")));
        assert!(!scoped(&s.replace(NAME, "kernel")));
        assert!(!signature("Payload SHA256 digest: OK"));
        assert_eq!(IMAGES.lines().count(), 22);
    }
}

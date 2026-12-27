// SPDX-License-Identifier: MIT
// Runs only in the authenticated Fedora mount namespace. No user-supplied
// command, device, filesystem path, or passphrase is passed to a shell.
#[path = "vault_read.rs"]
mod vault_read;
#[path = "raw.rs"]
mod raw;
pub(crate) use raw::{raw_attach, raw_serve};
use crate::fedora::{account_at, Identity};
use std::{
    ffi::{c_char, c_void, CStr, CString},
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::{
        fd::AsRawFd,
        unix::{
            fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
            process::CommandExt,
        },
    },
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
};
const ROOT: &str = "/var/lib/uke-recovery";
const USB: &str = "/run/uke-usb";
const RESERVE: u64 = 2 << 30;
fn invalid() -> io::Error {
    io::ErrorKind::InvalidInput.into()
}
fn deny() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}
fn ensure(v: bool) -> io::Result<()> {
    if v {
        Ok(())
    } else {
        Err(invalid())
    }
}
fn tool(bin: &str) -> Command {
    let mut c = Command::new(format!("/usr/bin/{bin}"));
    c.env_clear()
        .env("LC_ALL", "C.UTF-8")
        .env("PATH", "/usr/bin:/usr/sbin")
        .env("HOME", "/root")
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    c
}
fn out(c: &mut Command) -> io::Result<String> {
    let mut child = c.stdout(Stdio::piped()).spawn()?;
    let mut result = String::new();
    let read = child
        .stdout
        .take()
        .unwrap()
        .take(65536)
        .read_to_string(&mut result);
    let status = child.wait()?;
    read?;
    ensure(status.success() && result.len() < 65536)?;
    Ok(result.trim().to_owned())
}
fn run(c: &mut Command) -> io::Result<()> {
    ensure(c.stdout(Stdio::null()).status()?.success())
}
fn key_id(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, c)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                c == b'-'
            } else {
                c.is_ascii_hexdigit()
            }
        })
}
fn uuid() -> io::Result<String> {
    let id = fs::read_to_string("/proc/sys/kernel/random/uuid")?
        .trim()
        .to_owned();
    ensure(key_id(&id))?;
    Ok(id)
}
fn protected(dir: &Path) -> io::Result<()> {
    let parent = dir.parent().ok_or_else(deny)?;
    let st = parent.symlink_metadata()?;
    ensure(
        st.is_dir() && st.uid() == 0 && st.mode() & 0o022 == 0 && parent.canonicalize()? == parent,
    )?;
    if !dir.try_exists()? {
        fs::DirBuilder::new().mode(0o700).create(dir)?;
    }
    let st = dir.symlink_metadata()?;
    ensure(st.is_dir() && st.uid() == 0 && st.mode() & 0o022 == 0 && dir.canonicalize()? == dir)
}
fn store(name: &str) -> io::Result<PathBuf> {
    protected(Path::new(ROOT))?;
    let dir = Path::new(ROOT).join(name);
    protected(&dir)?;
    ensure(dir.metadata()?.mode() & 0o077 == 0)?;
    Ok(dir)
}
fn mount(path: &str) -> io::Result<String> {
    let table = fs::read_to_string("/proc/self/mountinfo")?;
    table
        .lines()
        .find(|l| l.split_whitespace().nth(4) == Some(path))
        .and_then(|l| {
            l.split_once(" - ")?
                .1
                .split_whitespace()
                .next()
                .map(String::from)
        })
        .ok_or_else(deny)
}
fn usb() -> io::Result<&'static Path> {
    ensure(matches!(mount(USB)?.as_str(), "ext4" | "exfat"))?;
    Ok(Path::new(USB))
}
fn free(dir: &Path) -> io::Result<u64> {
    out(tool("df").args(["-B1", "--output=avail", "--"]).arg(dir))?
        .split_whitespace()
        .last()
        .ok_or_else(invalid)?
        .parse()
        .map_err(|_| invalid())
}
fn used(roots: &[&str]) -> io::Result<u64> {
    out(tool("du").args(["-sx", "-B1", "--"]).args(roots))?
        .lines()
        .try_fold(0u64, |sum, row| {
            sum.checked_add(
                row.split_whitespace()
                    .next()
                    .ok_or_else(invalid)?
                    .parse()
                    .map_err(|_| invalid())?,
            )
            .ok_or_else(invalid)
        })
}
fn budget(dir: &Path, needed: u64) -> io::Result<()> {
    if free(dir)? < RESERVE.saturating_add(needed) {
        Err(io::ErrorKind::StorageFull.into())
    } else {
        Ok(())
    }
}
struct Staged(PathBuf);
impl Drop for Staged {
    fn drop(&mut self) {
        // Only freshly created, private staging objects are ever removed.
        if !self.0.starts_with(USB) && self.0.is_dir() {
            let _ = fs::remove_dir_all(&self.0);
        } else {
            let _ = fs::remove_file(&self.0);
        }
    }
}
fn create(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
}
fn publish(src: &Path, dst: &Path) -> io::Result<()> {
    unsafe extern "C" {
        fn renameat2(a: i32, s: *const i8, b: i32, t: *const i8, flags: u32) -> i32;
    }
    let s = CString::new(src.as_os_str().as_encoded_bytes()).map_err(|_| invalid())?;
    let t = CString::new(dst.as_os_str().as_encoded_bytes()).map_err(|_| invalid())?;
    if unsafe { renameat2(-100, s.as_ptr().cast(), -100, t.as_ptr().cast(), 1) } != 0 {
        return Err(io::Error::last_os_error());
    }
    File::open(dst.parent().ok_or_else(invalid)?)?.sync_all()
}
fn remote(host: &str) -> io::Result<()> {
    let (name, dns) = host.split_once('@').ok_or_else(invalid)?;
    ensure(
        host.len() <= 160
            && [name, dns].iter().all(|field| {
                field
                    .as_bytes()
                    .first()
                    .is_some_and(u8::is_ascii_alphanumeric)
                    && field
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            }),
    )
}
// Empty selector retains the existing all-files chain. Partial USB backups
// get separate local heads and incremental inventories per set of roots.
fn scope_mask(scope: &str) -> io::Result<u8> {
    if scope.is_empty() {
        return Ok(15);
    }
    let n = scope
        .strip_prefix('@')
        .and_then(|s| s.parse::<u8>().ok())
        .ok_or_else(invalid)?;
    ensure((1..15).contains(&n) && scope == format!("@{n}"))?;
    Ok(n)
}
fn backup_roots(home: &str, mask: u8, has_opt: bool) -> io::Result<Vec<&str>> {
    ensure((1..=15).contains(&mask))?;
    let mut roots = Vec::new();
    if mask & 2 != 0 {
        roots.push("etc")
    }
    if mask & 4 != 0 {
        roots.push("usr")
    }
    if mask & 8 != 0 {
        roots.push("var/lib")
    }
    if mask & 1 != 0 {
        roots.push(home)
    }
    if mask & 4 != 0 && has_opt {
        roots.push("opt")
    }
    Ok(roots)
}
fn validate_key(key: &str) -> io::Result<()> {
    ensure(key.chars().count() >= 12 && key.len() <= 256 && !key.chars().any(char::is_control))
}
fn spec(op: u8, arg: &str) -> io::Result<(&str, &str)> {
    let (host, key) = arg.split_once('|').ok_or_else(invalid)?;
    if matches!(op, 43 | 44) {
        remote(host)?;
    } else {
        scope_mask(host)?;
    }
    validate_key(key)?;
    Ok((host, key))
}
fn ssh(
    user: &str,
    who: &Identity,
    host: &str,
    script: &str,
    file: Option<File>,
) -> io::Result<String> {
    remote(host)?;
    let home = format!("/home/{user}");
    let mut c = tool("ssh");
    c.current_dir(&home)
        .env("HOME", &home)
        .args([
            "-T",
            "-F",
            "/dev/null",
            "-oBatchMode=yes",
            "-oConnectTimeout=15",
            "-oServerAliveInterval=15",
            "-oServerAliveCountMax=3",
            "-oStrictHostKeyChecking=yes",
            "-oIdentitiesOnly=yes",
            "-oClearAllForwardings=yes",
            "-oForwardAgent=no",
            "-oUpdateHostKeys=no",
            "-oPasswordAuthentication=no",
            "-oPreferredAuthentications=publickey",
        ])
        .arg(format!("-oUserKnownHostsFile={home}/.ssh/known_hosts"))
        .arg("-i")
        .arg(format!("{home}/.ssh/id_ed25519"))
        .args(["--", host, script]);
    if let Some(f) = file {
        c.stdin(f);
    }
    let (uid, gid) = (who.uid, who.gid);
    unsafe {
        c.pre_exec(move || {
            unsafe extern "C" {
                fn setgroups(n: usize, g: *const u32) -> i32;
                fn setgid(g: u32) -> i32;
                fn setuid(u: u32) -> i32;
            }
            if setgroups(0, std::ptr::null()) != 0 || setgid(gid) != 0 || setuid(uid) != 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    out(&mut c).map_err(|_| io::ErrorKind::NotConnected.into())
}
fn tar_args(c: &mut Command, roots: &[&str], inventory: &Path) {
    c.args(["--create", "--file=-", "--listed-incremental"])
        .arg(inventory)
        .args([
            "--one-file-system",
            "--numeric-owner",
            "--acls",
            "--xattrs",
            "--selinux",
            "--sparse",
            "--exclude=etc/shadow",
            "--exclude=etc/shadow-",
            "--exclude=etc/gshadow*",
            "--exclude=etc/security/opasswd",
            "--exclude=etc/NetworkManager/system-connections",
            "--exclude=etc/ssh/ssh_host_*",
            "--exclude=etc/krb5.keytab",
            "--exclude=etc/pki/*/private",
            "--exclude=etc/ssl/private",
            "--exclude=etc/letsencrypt",
            "--exclude=etc/samba/secrets*",
            "--exclude=etc/credstore*",
            "--exclude=etc/wireguard",
            "--exclude=etc/openvpn",
            "--exclude=etc/crypttab",
            "--exclude=etc/luks*",
            "--exclude=etc/machine-id",
            "--exclude=etc/wpa_supplicant",
            "--exclude=usr/lib/firmware",
            "--exclude=var/lib/uke-recovery",
            "--exclude=var/lib/NetworkManager",
            "--exclude=var/lib/iwd",
            "--exclude=var/lib/bluetooth",
            "--exclude=var/lib/systemd/random-seed",
            "--exclude=var/lib/systemd/credential.secret",
            "--exclude=var/lib/samba/private",
            "--exclude=var/lib/tailscale",
            "--exclude=var/lib/sss",
            "--exclude=.ssh",
            "--exclude=.gnupg",
            "--exclude=.pki",
            "--exclude=.cache",
            "--exclude=.mozilla",
            "--exclude=.netrc",
            "--exclude=.aws",
            "--exclude=.azure",
            "--exclude=.docker/config.json",
            "--exclude=.npmrc",
            "--exclude=.env",
            "--exclude=.env.local",
            "--exclude=.git-credentials",
            "--exclude=*.key",
            "--exclude=*.pem",
            "--exclude=*.p12",
            "--exclude=.password-store",
            "--exclude=.local/share/kwalletd",
            "--exclude=.local/share/keyrings",
            "--exclude=.config/gh",
            "--exclude=.config/glab-cli",
            "--exclude=.config/git/credentials",
            "--exclude=.config/gcloud",
            "--exclude=.config/rclone",
            "--exclude=.config/containers/auth.json",
            "--exclude=.config/chromium",
            "--exclude=.config/google-chrome",
            "--exclude=.kube",
            "--exclude=*.kdbx",
            "--exclude=.bash_history",
            "--exclude=.zsh_history",
            "--exclude=persist",
            "--exclude=boot",
            "--exclude=efi",
            "--",
        ])
        .args(roots);
}
// Hash the stream independently of the later read-back. Both full and incremental
// archives stop at the same hard byte budget, including on compressed filesystems.
fn copy_ciphertext(mut input: impl Read, mut output: &File, mut limit: u64) -> io::Result<String> {
    let mut hash = tool("sha256sum")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut pipe = hash.stdin.take().unwrap();
    let mut buf = vec![0u8; 256 << 10];
    let write = (|| -> io::Result<()> {
        loop {
            let n = input.read(&mut buf)?;
            if n == 0 {
                break;
            }
            limit = limit
                .checked_sub(n as u64)
                .ok_or(io::ErrorKind::StorageFull)?;
            output.write_all(&buf[..n])?;
            pipe.write_all(&buf[..n])?;
        }
        output.sync_all()
    })();
    drop(pipe);
    let check = hash.wait_with_output()?;
    write?;
    ensure(check.status.success())?;
    Ok(hash_line(std::str::from_utf8(&check.stdout).map_err(|_| invalid())?)?.to_owned())
}
fn gpg_pipe(key: &str, home: &Path) -> io::Result<(Command, io::PipeReader)> {
    let (rx, mut tx) = io::pipe()?;
    tx.write_all(key.as_bytes())?;
    tx.write_all(b"\n")?;
    drop(tx);
    let fd = rx.as_raw_fd();
    let mut gpg = tool("gpg");
    gpg.arg("--homedir")
        .arg(home)
        .args([
            "--no-options",
            "--batch",
            "--no-autostart",
            "--s2k-count",
            "65011712",
            "--no-symkey-cache",
            "--pinentry-mode",
            "loopback",
            "--passphrase-fd",
        ])
        .arg(fd.to_string());
    unsafe {
        gpg.pre_exec(move || {
            unsafe extern "C" {
                fn fcntl(fd: i32, cmd: i32, ...) -> i32;
            }
            if fcntl(fd, 2, 0) < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    Ok((gpg, rx))
}
fn encrypt(
    tar: &mut Command,
    key: &str,
    output: &File,
    home: &Path,
    limit: u64,
) -> io::Result<String> {
    let (mut gpg, rx) = gpg_pipe(key, home)?;
    gpg.args([
        "--cipher-algo",
        "AES256",
        "--compress-algo",
        "none",
        "--output",
        "-",
        "--symmetric",
    ])
    .stdout(Stdio::piped());
    let mut src = tar.stdout(Stdio::piped()).spawn()?;
    let result = gpg.stdin(src.stdout.take().unwrap()).spawn();
    drop(gpg);
    drop(rx);
    let stream = result.and_then(|mut child| {
        let result = copy_ciphertext(child.stdout.take().unwrap(), output, limit);
        let status = child.wait()?;
        let hash = result?;
        ensure(status.success())?;
        Ok(hash)
    });
    let status = src.wait()?;
    let hash = stream?;
    ensure(status.success())?;
    Ok(hash)
}
fn hash_line(line: &str) -> io::Result<&str> {
    let digest = line.split_whitespace().next().ok_or_else(invalid)?;
    ensure(digest.len() == 64 && digest.bytes().all(|b| b.is_ascii_hexdigit()))?;
    Ok(digest)
}
fn digest(path: &Path) -> io::Result<String> {
    let f = OpenOptions::new()
        .read(true)
        .custom_flags(0x20000 | 0x800)
        .open(path)?;
    ensure(f.metadata()?.is_file())?;
    Ok(hash_line(&out(tool("sha256sum").stdin(f))?)?.to_owned())
}
fn backup(user: &str, who: &Identity, op: u8, arg: &str) -> io::Result<String> {
    let (selector, key) = spec(op, arg)?;
    let (host, mask) = if matches!(op, 43 | 44) {
        (selector, 15)
    } else {
        ("", scope_mask(selector)?)
    };
    crate::maintenance::resources()?;
    let state = store("vault")?;
    let dest = if host.is_empty() { usb()? } else { &state };
    let remote_limit = if host.is_empty() {
        u64::MAX
    } else {
        let v = ssh(
            user,
            who,
            host,
            "command -v sha256sum >/dev/null && df -Pk .",
            None,
        )?;
        let kb = v
            .lines()
            .last()
            .and_then(|row| row.split_whitespace().nth(3))
            .and_then(|s| s.parse::<u64>().ok())
            .ok_or_else(invalid)?;
        kb.saturating_mul(1024).saturating_sub(RESERVE)
    };
    let id = uuid()?;
    let head = state.join(format!("{user}~{selector}.head"));
    let inv = state.join(format!("{id}.snar"));
    let tmp = state.join(format!(".{id}.tmp"));
    create(&tmp)?;
    let staged = Staged(tmp);
    let mut chain = String::new();
    if op == 42 || op == 44 {
        File::open(&head)
            .map_err(|_| deny())?
            .take(16000)
            .read_to_string(&mut chain)?;
        ensure(chain.len() < 16000)?;
        for row in chain.lines() {
            let (base, sha) = row.split_once(' ').ok_or_else(invalid)?;
            ensure(key_id(base) && hash_line(sha)? == sha)?;
            let old = if host.is_empty() {
                digest(&dest.join(format!("{base}.tar.gpg")))?
            } else {
                hash_line(&ssh(
                    user,
                    who,
                    host,
                    &format!("cd UkeRecovery && sha256sum {base}.tar.gpg"),
                    None,
                )?)?
                .to_owned()
            };
            if old != sha {
                return Err(deny());
            }
        }
        let base = chain
            .lines()
            .last()
            .and_then(|row| row.split_once(' '))
            .ok_or_else(deny)?
            .0;
        fs::copy(state.join(format!("{base}.snar")), &staged.0)?;
    }
    let home = format!("home/{user}");
    let roots = backup_roots(&home, mask, Path::new("/opt").try_exists()?)?;
    for root in &roots {
        let path = Path::new("/").join(root);
        ensure(path.canonicalize()? == path && path.is_dir())?;
    }
    let mut tar = tool("tar");
    tar.current_dir("/");
    tar_args(&mut tar, &roots, &staged.0);
    let paths: Vec<_> = roots.iter().map(|s| format!("/{s}")).collect();
    let total = if chain.is_empty() {
        used(&paths.iter().map(String::as_str).collect::<Vec<_>>())?
    } else {
        0
    };
    budget(&state, 128 << 20)?;
    let limit = free(dest)?
        .saturating_sub(RESERVE + (128 << 20))
        .min(remote_limit);
    if limit == 0 || limit < total.saturating_add(total / 8) {
        return Err(io::ErrorKind::StorageFull.into());
    }
    let name = format!("{id}.tar.gpg");
    let path = dest.join(format!(".{id}.part"));
    let file = create(&path)?;
    let stage = Staged(path);
    let gnupg = Path::new("/run").join(format!("uke-gpg-{id}"));
    fs::DirBuilder::new().mode(0o700).create(&gnupg)?;
    let gp = Staged(gnupg);
    let hash = encrypt(&mut tar, key, &file, &gp.0, limit)?;
    drop(file);
    let sha = digest(&stage.0)?;
    ensure(sha == hash)?;
    chain.push_str(&format!("{id} {sha}\n"));
    // A portable, ordered SHA256SUMS accompanies every generation. A lost
    // Fedora installation must not be the only record of the restore order.
    let sums = manifest(&chain)?;
    let sums_path = dest.join(format!(".{id}.sums.part"));
    let mut sums_file = create(&sums_path)?;
    let sums_tmp = Staged(sums_path);
    sums_file.write_all(sums.as_bytes())?;
    sums_file.sync_all()?;
    drop(sums_file);
    if host.is_empty() {
        publish(&stage.0, &dest.join(&name))?;
        publish(&sums_tmp.0, &dest.join(format!("{id}.sha256")))?;
    } else {
        // Only a validated random UUID is interpolated into the fixed remote operations.
        let upload=format!("umask 077; mkdir -p UkeRecovery && cd UkeRecovery && set -C && cat >{id}.part && sha256sum {id}.part");
        let reply = ssh(user, who, host, &upload, Some(File::open(&stage.0)?))?;
        ensure(hash_line(&reply)? == sha)?;
        ssh(
            user,
            who,
            host,
            &format!("umask 077; cd UkeRecovery && set -C && cat >{id}.sha256 && ln -- {id}.part {name} && rm -- {id}.part"),
            Some(File::open(&sums_tmp.0)?),
        )?;
    }
    File::open(&staged.0)?.sync_all()?;
    publish(&staged.0, &inv)?;
    let mut f = create(&staged.0)?;
    f.write_all(chain.as_bytes())?;
    f.sync_all()?;
    fs::rename(&staged.0, head)?;
    File::open(&state)?.sync_all()?;
    Ok(chain)
}
fn manifest(chain: &str) -> io::Result<String> {
    let mut sums = String::new();
    for line in chain.lines() {
        let (id, digest) = line.split_once(' ').ok_or_else(invalid)?;
        ensure(key_id(id) && hash_line(digest)? == digest)?;
        sums.push_str(&format!("{digest}  {id}.tar.gpg\n"));
    }
    ensure(!sums.is_empty())?;
    Ok(sums)
}
fn entry(name: &str) -> io::Result<PathBuf> {
    ensure(
        !name.is_empty()
            && name.len() <= 1024
            && !name.contains(['\\', ':'])
            && !name.chars().any(char::is_control),
    )?;
    let mut path = PathBuf::new();
    for item in Path::new(name).components() {
        match item {
            Component::Normal(n) => {
                ensure(n.len() <= 255)?;
                path.push(n);
            }
            Component::CurDir => (),
            _ => return Err(invalid()),
        }
    }
    ensure(path.components().count() <= 48)?;
    Ok(path)
}
fn archive_name(name: &str) -> bool {
    let n = name.to_ascii_lowercase();
    !name.starts_with('.')
        && name.len() <= 220
        && !name.contains('/')
        && entry(name).is_ok()
        && [
            ".tar", ".tar.gz", ".tgz", ".tar.xz", ".tar.zst", ".zip", ".7z",
        ]
        .iter()
        .any(|ext| n.ends_with(ext))
}
fn archive_dir(user: &str, prefix: &str) -> io::Result<PathBuf> {
    let dir = match prefix {
        "USB" => usb()?.to_owned(),
        "GitHub" => Path::new(ROOT).join("downloads"),
        "Downloads" | "İndirilenler" => Path::new("/home").join(user).join(prefix),
        _ => return Err(invalid()),
    };
    ensure(dir.canonicalize()? == dir && dir.is_dir())?;
    Ok(dir)
}
fn archives(user: &str) -> io::Result<String> {
    let mut rows = vec![];
    for prefix in ["USB", "GitHub", "Downloads", "İndirilenler"] {
        let Ok(dir) = archive_dir(user, prefix) else {
            continue;
        };
        for f in fs::read_dir(dir)?.take(4096) {
            let f = f?;
            if let Some(name) = f.file_name().to_str() {
                if archive_name(name) && f.file_type()?.is_file() {
                    rows.push(format!("{prefix}:{name}"));
                    if rows.len() == 128 {
                        break;
                    }
                }
            }
        }
        if rows.len() == 128 {
            break;
        }
    }
    rows.sort();
    Ok(rows.join("\n"))
}
// Resolve the stock library inside Fedora only. No initramfs dependency.
// Use the streaming reader exclusively, never the library's path writer.
type Ptr = *mut c_void;
unsafe extern "C" {
    fn dlopen(name: *const c_char, mode: i32) -> Ptr;
    fn dlsym(lib: Ptr, name: *const c_char) -> Ptr;
    fn dlclose(lib: Ptr) -> i32;
}
struct Library(Ptr);
impl Drop for Library {
    fn drop(&mut self) {
        unsafe {
            dlclose(self.0);
        }
    }
}
struct Reader(Ptr, unsafe extern "C" fn(Ptr) -> i32);
impl Drop for Reader {
    fn drop(&mut self) {
        unsafe {
            (self.1)(self.0);
        }
    }
}
fn unpack(file: &File, dest: Option<&Path>, limit: u64) -> io::Result<String> {
    scan(file.as_raw_fd(), dest, limit, None)
}
fn scan(
    fd: i32,
    dest: Option<&Path>,
    limit: u64,
    mut vault: Option<&mut vault_read::Inventory>,
) -> io::Result<String> {
    unsafe {
        let handle = dlopen(c"/usr/lib64/libarchive.so.13".as_ptr(), 2);
        ensure(!handle.is_null())?;
        let lib = Library(handle);
        macro_rules! sym {
            ($name:literal,$ty:ty) => {{
                let p = dlsym(lib.0, concat!($name, "\0").as_ptr().cast());
                ensure(!p.is_null())?;
                std::mem::transmute::<Ptr, $ty>(p)
            }};
        }
        type Init = unsafe extern "C" fn(Ptr) -> i32;
        type Name = unsafe extern "C" fn(Ptr) -> *const c_char;
        let release = sym!("archive_read_free", Init);
        let r = sym!("archive_read_new", unsafe extern "C" fn() -> Ptr)();
        ensure(!r.is_null())?;
        let _guard = Reader(r, release);
        if vault.is_some() {
            ensure(sym!("archive_read_support_format_tar", Init)(r) == 0)?;
        } else {
            for enable in [
                sym!("archive_read_support_filter_gzip", Init),
                sym!("archive_read_support_filter_xz", Init),
                sym!("archive_read_support_filter_zstd", Init),
                sym!("archive_read_support_format_zip", Init),
                sym!("archive_read_support_format_tar", Init),
                sym!("archive_read_support_format_7zip", Init),
            ] {
                ensure(enable(r) == 0)?;
            }
        }
        let open = sym!(
            "archive_read_open_fd",
            unsafe extern "C" fn(Ptr, i32, usize) -> i32
        );
        let next = sym!(
            "archive_read_next_header",
            unsafe extern "C" fn(Ptr, *mut Ptr) -> i32
        );
        let name = sym!("archive_entry_pathname", Name);
        let symlink = sym!("archive_entry_symlink", Name);
        let hardlink = sym!("archive_entry_hardlink", Name);
        let kind = sym!("archive_entry_filetype", unsafe extern "C" fn(Ptr) -> u32);
        let size = sym!("archive_entry_size", unsafe extern "C" fn(Ptr) -> i64);
        let read = sym!(
            "archive_read_data",
            unsafe extern "C" fn(Ptr, *mut c_void, usize) -> isize
        );
        ensure(open(r, fd, 65536) == 0)?;
        let mut e = std::ptr::null_mut();
        let mut count = 0;
        let mut total = 0u64;
        let mut list = String::new();
        let mut buf = vec![0u8; 65536];
        loop {
            let rc = next(r, &mut e);
            if rc == 1 {
                break;
            }
            count += 1;
            ensure(
                rc == 0 && !e.is_null() && count <= if vault.is_some() { 1_000_000 } else { 10000 },
            )?;
            let raw = name(e);
            if let Some(ref mut inv) = vault {
                ensure(!raw.is_null())?;
                if kind(e) == 0o100000 && symlink(e).is_null() && hardlink(e).is_null() {
                    if let Ok(path) = CStr::from_ptr(raw).to_str() {
                        inv.visit(path, size(e), |buf| {
                            read(r, buf.as_mut_ptr().cast(), buf.len())
                        })?;
                    }
                }
                continue;
            }
            ensure(!raw.is_null() && symlink(e).is_null() && hardlink(e).is_null())?;
            let path = entry(CStr::from_ptr(raw).to_str().map_err(|_| invalid())?)?;
            let folder = kind(e) == 0o040000;
            ensure(folder || (kind(e) == 0o100000 && !path.as_os_str().is_empty()))?;
            let bytes = u64::try_from(size(e)).map_err(|_| invalid())?;
            ensure(!folder || bytes == 0)?;
            total = total.checked_add(bytes).ok_or_else(invalid)?;
            if total > limit {
                return Err(io::ErrorKind::StorageFull.into());
            }
            if list.len() < 48000 && count <= 256 {
                list.push_str(&format!("\n{bytes}\t{}", path.display()));
            }
            if let Some(root) = dest {
                let target = root.join(&path);
                if folder {
                    fs::create_dir_all(target)?;
                    continue;
                }
                fs::create_dir_all(target.parent().ok_or_else(invalid)?)?;
                let mut f = create(&target)?;
                let mut written = 0;
                loop {
                    let n = read(r, buf.as_mut_ptr().cast(), buf.len());
                    if n == 0 {
                        break;
                    }
                    ensure(n > 0)?;
                    written += n as u64;
                    ensure(written <= bytes)?;
                    f.write_all(&buf[..n as usize])?;
                }
                ensure(written == bytes)?;
                f.sync_all()?;
            }
        }
        ensure(count > 0)?;
        Ok(format!("{count}\t{total}{list}"))
    }
}
fn archive(user: &str, who: &Identity, arg: &str, extract: bool) -> io::Result<String> {
    let (prefix, name) = arg.split_once(':').ok_or_else(invalid)?;
    ensure(archive_name(name))?;
    let dir = archive_dir(user, prefix)?;
    let path = dir.join(name);
    let f = OpenOptions::new()
        .read(true)
        .custom_flags(0x20000 | 0x800)
        .open(path)?;
    let st = f.metadata()?;
    ensure(
        st.is_file()
            && st.len() <= 8 << 30
            && (matches!(prefix, "USB" | "GitHub") || st.uid() == who.uid),
    )?;
    if !extract {
        return unpack(&f, None, 8 << 30);
    }
    crate::maintenance::resources()?;
    let state = store("vault")?;
    let target = Path::new("/home")
        .join(user)
        .join(format!("Uke-{}", uuid()?));
    let tmp = state.join(uuid()?);
    fs::DirBuilder::new().mode(0o700).create(&tmp)?;
    let stage = Staged(tmp);
    let bytes = free(&state)?
        .saturating_sub(RESERVE + (128 << 20))
        .min(8 << 30);
    unpack(&f, Some(&stage.0), bytes)?;
    // All content is regular files and directories, still inside root-only staging.
    run(tool("chown")
        .args(["-R", "--"])
        .arg(format!("{}:{}", who.uid, who.gid))
        .arg(&stage.0))?;
    publish(&stage.0, &target)?;
    Ok(target.display().to_string())
}
fn btrfs(path: &Path) -> bool {
    mount("/").as_deref().is_ok_and(|v| v == "btrfs")
        && run(tool("btrfs").args(["subvolume", "show"]).arg(path)).is_ok()
}
fn snapshots(op: u8, arg: &str) -> io::Result<String> {
    ensure(btrfs(Path::new("/")))?;
    let base = store("snapshots")?;
    if op == 50 {
        let mut rows = vec![];
        for ent in fs::read_dir(&base)?.take(256) {
            let ent = ent?;
            let name = ent.file_name().to_string_lossy().to_string();
            if ent.file_type()?.is_dir() && key_id(&name) && btrfs(&ent.path()) {
                rows.push(name);
            }
        }
        rows.sort();
        return Ok(rows.join("\n"));
    }
    crate::maintenance::resources()?;
    budget(&base, 0)?;
    let (src, name) = if op == 51 {
        (PathBuf::from("/"), uuid()?)
    } else {
        ensure(key_id(arg))?;
        let path = base.join(arg);
        ensure(path.canonicalize()? == path && btrfs(&path))?;
        (path, format!("clone-{}", uuid()?))
    };
    let dst = base.join(name);
    let mut cmd = tool("btrfs");
    cmd.args(["subvolume", "snapshot"]);
    if op == 51 {
        cmd.arg("-r");
    }
    run(cmd.arg(src).arg(&dst))?;
    Ok(dst.display().to_string())
}
fn cache_size() -> io::Result<u64> {
    let mut bytes = 0;
    for p in ["/var/cache/libdnf5", "/var/cache/dnf"] {
        let path = Path::new(p);
        if path.try_exists()? {
            ensure(
                path.is_dir()
                    && path.canonicalize()? == path
                    && path.metadata()?.uid() == 0
                    && path.metadata()?.mode() & 0o022 == 0,
            )?;
            bytes += used(&[p])?;
        }
    }
    Ok(bytes)
}
pub fn request(op: u8, arg: &str, user: &str) -> io::Result<String> {
    ensure(
        !user.is_empty()
            && user.len() <= 64
            && user != ".."
            && user != "."
            && user
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c)),
    )?;
    let who = account_at(user, Path::new("/"))?;
    match op {
        40 if arg.is_empty() => Ok(format!(
            "{}\t{}\t{}\t{}",
            free(Path::new("/"))?,
            usb().and_then(free).unwrap_or(0),
            u8::from(btrfs(Path::new("/"))),
            cache_size()?
        )),
        41..=44 => backup(user, &who, op, arg),
        45 if arg.is_empty() => archives(user),
        46 | 47 => archive(user, &who, arg, op == 47),
        48 => raw::request(arg),
        49 if arg.is_empty() => {
            let before = cache_size()?;
            run(tool("dnf5").args(["--no-plugins", "--cacheonly", "clean", "packages"]))?;
            Ok(before.saturating_sub(cache_size()?).to_string())
        }
        50 | 51 if arg.is_empty() => snapshots(op, arg),
        52 if key_id(arg) => snapshots(op, arg),
        53..=59 => vault_read::request(op, arg, user, &who),
        _ => Err(invalid()),
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn manifest_preserves_dependency_order() {
        let base = "bfe2d94d-9729-4a41-b1c4-3c55eabbc8f7";
        let delta = "0448d56c-0a4c-4b7f-9eaa-0ee503860f3e";
        let a = "a".repeat(64);
        let b = "b".repeat(64);
        assert_eq!(
            manifest(&format!("{base} {a}\n{delta} {b}\n")).unwrap(),
            format!("{a}  {base}.tar.gpg\n{b}  {delta}.tar.gpg\n")
        );
        assert!(manifest("").is_err());
        assert!(manifest(&format!("../{base} {a}")).is_err());
        assert!(manifest(&format!("{base} {a} extra")).is_err());
        assert!(manifest(&format!("{base} invalid")).is_err());
    }
    #[test]
    fn scoped_usb_backups_are_canonical_and_separate() {
        for bad in ["@0", "@15", "@01", "@+1", "@-1", "@../../a", "host", "@1:"] {
            assert!(scope_mask(bad).is_err());
        }
        assert_eq!(scope_mask("").unwrap(), 15);
        assert!(spec(41, "@1|secret secret").is_ok());
        assert!(spec(43, "@1|secret secret").is_err());
        assert_eq!(
            backup_roots("home/test", 1, true).unwrap(),
            vec!["home/test"]
        );
        assert_eq!(
            backup_roots("home/test", 4, true).unwrap(),
            vec!["usr", "opt"]
        );
        assert_eq!(
            backup_roots("home/test", 10, false).unwrap(),
            vec!["etc", "var/lib"]
        );
        assert_eq!(
            backup_roots("home/test", 15, true).unwrap(),
            vec!["etc", "usr", "var/lib", "home/test", "opt"]
        );
    }
    #[test]
    fn destinations_and_secrets() {
        assert!(remote("owner@192.0.2.1").is_ok());
        assert!(remote("backup@nas.lan").is_ok());
        for host in [
            "",
            "-F@nas",
            "name@-o",
            "a@b/c",
            "a@b:foo",
            "root@a;id",
            "x@host\n",
            "x@@b",
            "x@user:pw",
        ] {
            assert!(remote(host).is_err(), "{host}");
        }
        assert!(spec(43, "owner@nas|example secret").is_ok());
        assert!(spec(41, "|short").is_err());
        assert!(spec(41, "host|secret secret").is_err());
        assert!(spec(43, "|secret secret").is_err());
        assert!(spec(43, "a@b|secret secret\n").is_err());
    }
    #[test]
    fn strict_entry_policy() {
        for item in [
            "../outside",
            "/root",
            "a/../../b",
            "a\\b",
            "a:b",
            "x\ny",
            "..",
        ] {
            assert!(entry(item).is_err(), "{item}");
        }
        assert_eq!(entry("./a/ok").unwrap(), Path::new("a/ok"));
        assert!(archive_name("IMG.tar.zst"));
        assert!(archive_name("my files.zip"));
        assert!(!archive_name("a/../../file.zip"));
        assert!(!archive_name("a.rpm"));
        assert!(key_id("bfe2d94d-9729-4a41-b1c4-3c55eabbc8f7"));
        assert!(!key_id("../../abc"));
    }
    #[test]
    fn scrubbed_archive_plan() {
        let mut cmd = tool("tar");
        tar_args(
            &mut cmd,
            &["etc", "usr", "home/demo"],
            Path::new("inventory"),
        );
        let args = cmd
            .get_args()
            .map(|a| a.to_str().unwrap())
            .collect::<Vec<_>>();
        for arg in [
            "--one-file-system",
            "--exclude=.ssh",
            "--exclude=etc/shadow",
            "--exclude=etc/NetworkManager/system-connections",
            "--exclude=usr/lib/firmware",
            "--exclude=var/lib/uke-recovery",
            "home/demo",
        ] {
            assert!(args.contains(&arg));
        }
        assert!(!args.contains(&"boot") && !args.contains(&"/"));
    }
    #[test]
    fn refuse_unknown_archive_actions() {
        for op in [40u8, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59] {
            assert!(request(op, "../../user", "demo").is_err());
        }
        assert!(request(40, "", "../../root").is_err());
    }
}

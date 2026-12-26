// SPDX-License-Identifier: MIT
//! Temporary OpenSSH listener inside the authenticated offline Fedora root.
#[path="pairing.rs"]
pub(crate) mod pairing;
use std::{
    fs,
    io::{self, Error, Result},
    net::{Ipv4Addr, TcpListener},
    os::unix::{fs::MetadataExt, process::CommandExt},
    path::Path,
    process::{Child, Command, Stdio},
    time::Duration,
};

const HOST: &str = "/etc/ssh/ssh_host_ed25519_key";
const PUBLIC: &str = "/etc/ssh/ssh_host_ed25519_key.pub";

fn run(binary: &str, args: &[&str]) -> Result<String> {
    let output = Command::new("/usr/bin/timeout")
        .args(["-k", "1", "8", binary])
        .args(args)
        .env_clear()
        .env("PATH", "/usr/sbin:/usr/bin")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()?;
    if !output.status.success() {
        return Err(Error::other("SSH operation failed"));
    }
    String::from_utf8(output.stdout).map_err(Error::other)
}

fn account<'a>(passwd: &'a str, user: &str) -> Result<(u32, &'a str)> {
    if !matches!(user, "" | "root" | "." | "..")
        && !user.starts_with('-')
        && user.len() <= 64
        && user
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        let mut rows = passwd
            .lines()
            .filter(|row| row.split(':').next() == Some(user));
        if let Some(row) = rows.next() {
            let fields: Vec<_> = row.split(':').collect();
            if let [_, _, uid, gid, _, home, _] = fields[..] {
                if let Ok(uid @ 1000..=65533) = uid.parse::<u32>() {
                    if matches!(gid.parse::<u32>(), Ok(1..=65533))
                        && rows.next().is_none()
                        && home == format!("/home/{user}")
                    {
                        return Ok((uid, home));
                    }
                }
            }
        }
    }
    Err(Error::other("Invalid Fedora login"))
}

fn check_keys(uid: u32, home: &str) -> Result<&'static str> {
    let home = Path::new(home);
    // A dedicated file takes precedence. An unsafe or dangling file must
    // never silently fall back to the regular Fedora login keys.
    let key = match fs::symlink_metadata(home.join(".ssh/uke_recovery_keys")) {
        Ok(_) => ".ssh/uke_recovery_keys",
        Err(e) if e.kind() == io::ErrorKind::NotFound => ".ssh/authorized_keys",
        Err(e) => return Err(e),
    };
    for (path, directory) in [
        (home.to_owned(), true),
        (home.join(".ssh"), true),
        (home.join(key), false),
    ] {
        let m = fs::symlink_metadata(path)?;
        if (m.uid() != uid && m.uid() != 0)
            || m.mode() & 0o022 != 0
            || !(if directory {
                m.is_dir()
            } else {
                m.is_file() && m.len() > 0
            })
        {
            return Err(Error::other("Missing or unsafe SSH keys"));
        }
    }
    Ok(key)
}

fn ipv4(addr: &str) -> Result<()> {
    let ip = addr.parse::<Ipv4Addr>().map_err(Error::other)?;
    if ip.octets()[0] == 0 || ip.is_loopback() || ip.octets()[0] >= 224 {
        return Err(Error::other("Invalid Wi-Fi address"));
    }
    Ok(())
}

fn device<'a>(rows: &'a str, addr: &str) -> Option<&'a str> {
    rows.lines().find_map(|row| {
        let mut fields = row.split_ascii_whitespace().skip(1);
        let name = fields.next()?;
        (fields.next()? == "inet"
            && fields.next()?.split_once('/')?.0 == addr
            && name.len() <= 15
            && name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b)))
        .then_some(name)
    })
}

fn wireless(addr: &str) -> Result<String> {
    ipv4(addr)?;
    let rows = run("/usr/bin/ip", &["-o", "-4", "addr", "show", "up"])?;
    if let Some(name) = device(&rows, addr) {
        let net = Path::new("/sys/class/net").join(name);
        if net.join("phy80211").is_dir() && fs::read_to_string(net.join("carrier"))?.trim() == "1" {
            return Ok(name.to_owned());
        }
    }
    Err(Error::other("Wi-Fi address unavailable"))
}

fn matches_key(public: &str, scan: &str, addr: &str) -> bool {
    // OpenSSH can print protocol banners on stdout. Require exactly one
    // non-comment key record, including the selected Wi-Fi address.
    let mut keys = scan
        .lines()
        .filter(|line| !line.is_empty() && !line.starts_with('#'));
    let Some(scan) = keys.next() else {
        return false;
    };
    if keys.next().is_some() {
        return false;
    }
    let mut fields = public.split_ascii_whitespace();
    fields.next() == Some("ssh-ed25519")
        && fields
            .next()
            .is_some_and(|key| scan.split_ascii_whitespace().eq([addr, "ssh-ed25519", key]))
}

fn fingerprint() -> Result<String> {
    run("/usr/bin/ssh-keygen", &["-l", "-E", "sha256", "-f", PUBLIC])?
        .split_ascii_whitespace()
        .nth(1)
        .filter(|s| s.starts_with("SHA256:") && s.len() == 50)
        .map(str::to_owned)
        .ok_or_else(|| Error::other("Invalid SSH host key"))
}

fn options(user: &str, addr: &str, key: &str, password: bool) -> Vec<String> {
    // Use the installed host key and crypto policy. Ignore any configured
    // Match blocks, alternative key sources and additional listen addresses.
    [
        "--fork",
        "--kill-child=KILL",
        "/usr/bin/timeout",
        "-k",
        "1",
        if password { "300" } else { "900" },
        "/usr/sbin/sshd",
        "-D",
        "-e",
        "-4",
        "-p",
        "22",
        "-h",
        HOST,
        "-f",
        "/etc/crypto-policies/back-ends/opensshserver.config",
        &format!("-oListenAddress={addr}"),
        &format!("-oAllowUsers={user}"),
        "-oPermitRootLogin=no",
        "-oUsePAM=yes",
        if password {"-oAuthenticationMethods=publickey password"} else {"-oAuthenticationMethods=publickey"},
        "-oPubkeyAuthentication=yes",
        if password {"-oPasswordAuthentication=yes"} else {"-oPasswordAuthentication=no"},
        "-oPermitEmptyPasswords=no",
        "-oMaxStartups=3:50:6",
        "-oKbdInteractiveAuthentication=no",
        &format!("-oAuthorizedKeysFile={key}"),
        "-oSubsystem=sftp internal-sftp",
        "-oStrictModes=yes",
        "-oDisableForwarding=yes",
        "-oPermitTunnel=no",
        "-oPidFile=none",
        "-oLoginGraceTime=30",
        "-oMaxAuthTries=3",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect()
}

// The worker retains CAP_SYS_ADMIN only until exec. Enter the PID namespace
// for future children now. unshare(1) forks timeout as PID 1 there and kills
// it on parent death. When PID 1 exits Linux also reaps detached SSH sessions.
fn guarded(args: &[String]) -> Command {
    unsafe extern "C" {
        fn prctl(option: i32, ...) -> i32;
        fn getppid() -> i32;
        fn unshare(flags: i32) -> i32;
    }
    const PR_SET_PDEATHSIG: i32 = 1;
    const SIGKILL: i32 = 9;
    const CLONE_NEWPID: i32 = 0x20000000;
    let parent = std::process::id() as i32;
    let mut command = Command::new("/usr/bin/unshare");
    command
        .args(args)
        .env_clear()
        .env("PATH", "/usr/sbin:/usr/bin")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    unsafe {
        command.pre_exec(move || {
            if prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0) < 0 || unshare(CLONE_NEWPID) < 0 {
                return Err(Error::last_os_error());
            }
            if getppid() != parent {
                return Err(io::ErrorKind::BrokenPipe.into());
            }
            Ok(())
        });
    }
    command
}

pub struct Remote {
    child: Child,
    device: String,
    addr: String,
    details: String,
}

impl Remote {
    pub fn info(&mut self) -> Result<String> {
        if self.child.try_wait()?.is_none() && wireless(&self.addr)? == self.device {
            return Ok(self.details.clone());
        }
        Err(Error::other("SSH unavailable"))
    }
}

impl Drop for Remote {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub fn start(user: &str, addr: &str, password: bool, temporary:&str) -> io::Result<Remote> {
    let guest=user.is_empty();
    let user=if guest {
        if !Path::new("/usr/bin/uke-guest-shell").is_file(){return Err(io::ErrorKind::PermissionDenied.into())}
        if password {temporary_shadow(temporary)?;}
        if !Path::new(HOST).try_exists()?{
            run("/usr/bin/ssh-keygen",&["-q","-t","ed25519","-N","","-f",HOST])?;
        }
        "recovery"
    }else{user};
    let passwd = fs::read_to_string("/etc/passwd")?;
    let (uid, home) = account(&passwd, user)?;
    let key = if Path::new(pairing::VOLATILE).try_exists()? {
        pairing::VOLATILE
    } else {
        match check_keys(uid, home) {
            Ok(key)=>key,
            // Missing public keys are expected during initial enrollment.
            Err(e) if password && e.kind()==io::ErrorKind::NotFound => "none",
            Err(e)=>return Err(e)
        }
    };
    let device = wireless(addr)?;
    let public = fs::read_to_string(PUBLIC)?;
    let fingerprint = fingerprint()?;
    // Never adopt a pre-existing listener, even one using this host key.
    drop(TcpListener::bind((addr, 22))?);
    let mut args=options(user,addr,key,password);
    if guest {
        args.retain(|v| !v.starts_with("-oSubsystem="));
        args.push("-oPermitUserRC=no".into());
    }
    let mut session = Remote {
        child: guarded(&args).spawn()?,
        device,
        addr: addr.to_owned(),
        details: format!("{}\t{user}\t{addr}\t22\t{fingerprint}",u8::from(password)),
    };
    for _ in 0..10 {
        std::thread::sleep(Duration::from_millis(100));
        if session.child.try_wait()?.is_some() {
            break;
        }
        if let Ok(scan) = run(
            "/usr/bin/ssh-keyscan",
            &["-4", "-T", "2", "-t", "ed25519", addr],
        ) {
            if matches_key(&public, &scan, addr) && session.child.try_wait()?.is_none() {
                return Ok(session);
            }
            break;
        }
    }
    Err(Error::other("Unverified SSH listener"))
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reject_root_patterns_and_invalid_addresses() {
        assert!(account("alice:x:1000:0::/home/alice:/bin/bash", "alice").is_err());
        let passwd = "alice:x:1000:1000::/home/alice:/bin/bash\nroot:x:0:0::/root:/bin/bash";
        assert_eq!(account(passwd, "alice").unwrap(), (1000, "/home/alice"));
        for user in [
            "",
            "root",
            "*",
            "!alice",
            "alice bob",
            "alice@*",
            "alice\n",
            "-a",
        ] {
            assert!(account(passwd, user).is_err());
        }
        for addr in [
            "",
            "::1",
            "0.0.0.0",
            "127.1.1.1",
            "239.1.2.3",
            "255.255.255.255",
            "10.0.0.1:22",
            "10.0.0.1\tfoo",
        ] {
            assert!(ipv4(addr).is_err());
        }
        let rows = "2: eth0    inet 192.0.2.11/24 scope global eth0\n3: wlan0    inet 192.0.2.1/24 scope global wlan0";
        assert_eq!(device(rows, "192.0.2.1"), Some("wlan0"));
        assert_eq!(device(rows, "192.0.2.10"), None);
        assert_eq!(device("2: ~eth0 inet 192.0.2.1/24", "192.0.2.1"), None);
    }

    #[test]
    fn restrict_new_listener_to_authenticated_session() {
        let args = options("alice", "192.0.2.1", ".ssh/authorized_keys",false);
        for rule in [
            "-oAllowUsers=alice",
            "-oListenAddress=192.0.2.1",
            "-oPermitRootLogin=no",
            "-oAuthenticationMethods=publickey",
            "-oAuthorizedKeysFile=.ssh/authorized_keys",
            "-oPasswordAuthentication=no",
            "-oKbdInteractiveAuthentication=no",
            "-oDisableForwarding=yes",
            "-oPermitTunnel=no",
            "-oPidFile=none",
            "--fork",
            "--kill-child=KILL",
            "/usr/bin/timeout",
            "900",
            "/usr/sbin/sshd",
            "-D",
            "-oUsePAM=yes",
        ] {
            assert!(args.iter().any(|arg| arg == rule), "{rule}");
        }
        assert_eq!(
            args.iter()
                .filter(|arg| arg.starts_with("-oListenAddress"))
                .count(),
            1
        );
        assert!(!args.iter().any(|arg| arg.contains("sshd_config")));
    }

    #[test]
    fn temporary_password_requires_local_opt_in(){
        let args=options("alice","192.0.2.1","none",true);
        for rule in ["300","-oAllowUsers=alice","-oAuthenticationMethods=publickey password",
            "-oPermitRootLogin=no","-oPasswordAuthentication=yes","-oPermitEmptyPasswords=no",
            "-oAuthorizedKeysFile=none","-oKbdInteractiveAuthentication=no","-oDisableForwarding=yes",
            "-oMaxAuthTries=3","-oUsePAM=yes"]{
            assert!(args.iter().any(|v|v==rule),"{rule}");
        }
        assert!(!args.iter().any(|v|v=="900"||v=="-oPasswordAuthentication=no"));
    }

    #[test]
    fn verify_listener_key_before_reporting_it() {
        let public = "ssh-ed25519 AAAA host";
        assert!(matches_key(
            public,
            "192.0.2.1 ssh-ed25519 AAAA\n",
            "192.0.2.1"
        ));
        assert!(matches_key(
            public,
            "# 192.0.2.1:22 SSH-2.0-OpenSSH_10.6\n192.0.2.1 ssh-ed25519 AAAA\n",
            "192.0.2.1"
        ));
        for scanned in [
            "# 192.0.2.1:22 SSH-2.0-OpenSSH_10.6\n",
            "192.0.2.1 ssh-ed25519 AAAA\n192.0.2.1 ssh-ed25519 BBBB",
            "# 192.0.2.1:22 SSH-2.0-OpenSSH_10.6\n192.0.2.1 ssh-ed25519 BBBB",
            "",
            "192.0.2.1 ssh-ed25519 BBBB",
            "192.0.2.2 ssh-ed25519 AAAA",
            "192.0.2.1 ssh-rsa AAAA",
        ] {
            assert!(!matches_key(public, scanned, "192.0.2.1"));
        }
    }

    #[test]
    fn require_safe_preinstalled_authorized_keys() {
        use std::os::unix::fs::{symlink, DirBuilderExt, PermissionsExt};
        let dir = std::env::temp_dir().join(format!("recovery-keys-{}", std::process::id()));
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let home = dir.to_str().unwrap();
        let uid = dir.metadata().unwrap().uid();
        let ssh = dir.join(".ssh");
        fs::DirBuilder::new().mode(0o700).create(&ssh).unwrap();
        let keys = ssh.join("authorized_keys");
        assert!(check_keys(uid, home).is_err());
        fs::write(&keys, "").unwrap();
        assert!(check_keys(uid, home).is_err());
        fs::write(&keys, "fixture").unwrap();
        fs::set_permissions(&keys, fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(check_keys(uid, home).unwrap(), ".ssh/authorized_keys");
        let dedicated = ssh.join("uke_recovery_keys");
        symlink("missing", &dedicated).unwrap();
        assert!(check_keys(uid, home).is_err());
        fs::remove_file(&dedicated).unwrap();
        fs::write(&dedicated, "fixture").unwrap();
        fs::set_permissions(&dedicated, fs::Permissions::from_mode(0o600)).unwrap();
        let key = check_keys(uid, home).unwrap();
        assert_eq!(key, ".ssh/uke_recovery_keys");
        let opts = options("alice", "192.0.2.1", key,false);
        assert!(opts.contains(&"-oAuthorizedKeysFile=.ssh/uke_recovery_keys".into()));
        assert!(opts.contains(&"-oSubsystem=sftp internal-sftp".into()));
        assert!(!opts.iter().any(|s| s.contains("authorized_keys")));
        fs::remove_file(dedicated).unwrap();
        fs::set_permissions(&keys, fs::Permissions::from_mode(0o620)).unwrap();
        assert!(check_keys(uid, home).is_err());
        fs::remove_file(&keys).unwrap();
        symlink("elsewhere", &keys).unwrap();
        assert!(check_keys(uid, home).is_err());
        fs::remove_file(&keys).unwrap();
        fs::remove_dir(ssh).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    #[ignore = "requires unshare -Ur and native util-linux"]
    fn installed_policy_stops_detached_ssh_children() {
        use std::io::Read;
        use std::sync::mpsc::channel;
        for expire in [false, true] {
            let mut args = options("alice", "192.0.2.1", ".ssh/authorized_keys",false);
            args.truncate(args.iter().position(|s| s == "/usr/sbin/sshd").unwrap());
            if expire {
                *args.last_mut().unwrap() = "1".to_owned();
            }
            args.extend(
                [
                    "/usr/bin/setsid",
                    "/usr/bin/sh",
                    "-c",
                    "printf a; exec sleep 6",
                ]
                .map(String::from),
            );
            let mut child = guarded(&args)
                .stdout(Stdio::piped())
                .stderr(Stdio::inherit())
                .spawn()
                .unwrap();
            let mut output = child.stdout.take().unwrap();
            let listener = Remote {
                child,
                device: String::new(),
                addr: String::new(),
                details: String::new(),
            };
            let mut byte = [0];
            output.read_exact(&mut byte).unwrap();
            assert_eq!(byte, [b'a']);
            let (tx, rx) = channel();
            std::thread::spawn(move || tx.send(output.read(&mut byte).unwrap()).ok());
            if !expire {
                drop(listener);
            }
            assert_eq!(rx.recv_timeout(Duration::from_secs(2)).unwrap(), 0);
        }
    }
}

// Called inside the disposable RAM root only. libxcrypt selects fresh entropy.
fn temporary_shadow(pass:&str)->io::Result<()> {
    use std::{ffi::{c_char,CStr,CString},os::unix::fs::OpenOptionsExt,io::Write};
    #[link(name="crypt")]
    unsafe extern "C"{
        fn crypt_gensalt_rn(prefix:*const c_char,count:usize,salt:*const c_char,n:i32,out:*mut c_char,len:i32)->*mut c_char;
        fn crypt_ra(pass:*const c_char,setting:*const c_char,data:*mut *mut std::ffi::c_void,size:*mut i32)->*mut c_char;
        fn explicit_bzero(p:*mut std::ffi::c_void,n:usize);
        fn free(p:*mut std::ffi::c_void);
    }
    if pass.chars().count()<12||pass.len()>128||pass.chars().any(char::is_control){return Err(io::ErrorKind::InvalidInput.into());}
    let mut salt=[0 as c_char;192];
    let mut buf=std::ptr::null_mut();let mut size=0;
    let mut key=CString::new(pass)?.into_bytes_with_nul();
    let hash=unsafe{
        let setting=crypt_gensalt_rn(c"$y$".as_ptr(),0,std::ptr::null(),0,salt.as_mut_ptr(),192);
        let raw=if setting.is_null(){std::ptr::null_mut()}else{crypt_ra(key.as_ptr().cast(),setting,&mut buf,&mut size)};
        explicit_bzero(key.as_mut_ptr().cast(),key.len());
        let value=if raw.is_null(){Vec::new()}else{CStr::from_ptr(raw).to_bytes().to_owned()};
        if !buf.is_null(){explicit_bzero(buf,size.max(0) as usize);free(buf)}
        value
    };
    if !hash.starts_with(b"$y$"){return Err(Error::other("temporary password unavailable"))}
    let mut f=fs::OpenOptions::new().create(true).write(true).truncate(true).mode(0o600).open("/etc/shadow")?;
    writeln!(f,"recovery:{}:::::::",std::str::from_utf8(&hash).map_err(Error::other)?)?;
    Ok(())
}

// SPDX-License-Identifier: MIT
//! Grafit opens the RAM interpreter as a separate /init worker. Only the
//! fixed read-only probes below cross the chroot, never a command line.
use super::*;
use crate::{fedora, Backend};
use std::{
    collections::BTreeMap,
    os::{
        fd::{FromRawFd, OwnedFd},
        unix::net::UnixStream,
    },
    process::{Command, Stdio},
    thread,
    time::Duration,
};

// The terminal has no installed-volume handles. In particular it must not
// replace the network broker's child or its framed control stream.
pub(crate) struct Terminal {
    pub(crate) link: fedora::Link,
    child: std::process::Child,
}
impl Drop for Terminal {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub(crate) fn open(b: &mut Backend, uid: u32, gid: u32) -> i32 {
    if std::process::id() != 1
        || !b.touched
        || b.terminal.is_some()
        || b.guest_active
        || b.fs_job.is_some()
        || b.detached.is_some()
        || b.provision_media
        || b.layout_frozen
        || !(1000..65534).contains(&uid) || gid == 0
        || !crate::repair::local_allowed()
    {
        return 9;
    }
    let start = || -> Result<_> {
        let (display, input) = UnixStream::pair()?;
        let (server, worker) = UnixStream::pair()?;
        display.set_read_timeout(Some(Duration::from_secs(8)))?;
        server.set_write_timeout(Some(Duration::from_secs(4)))?;
        // Blocking socket, no idle polling. The worker owns the only other
        // endpoint, so closing or killing it also releases this thread.
        thread::Builder::new()
            .name("uke-ram-probes".into())
            .spawn(move || {
                let _ = serve(server);
            })?;
        let child = Command::new("/init")
            .env_clear()
            .args(["--offline-terminal", &format!("{uid}:{gid}")])
            .env("UKE_LOCAL_WORKSPACE",crate::memory::limit().to_string())
            .stdin(Stdio::from(OwnedFd::from(input)))
            .stdout(Stdio::from(OwnedFd::from(worker)))
            .stderr(Stdio::null())
            .spawn()?;
        let mut terminal = Terminal { link: fedora::Link(display), child };
        let mut ready = [1];
        terminal.link.0.read_exact(&mut ready)?;
        check(ready == [0])?;
        Ok(terminal)
    };
    match start() {
        Ok(terminal) => {
            b.terminal = Some(terminal);
            crate::recovery_log::note("RAM terminal ready");
            0
        }
        Err(err) => {
            crate::recovery_log::note(&format!("RAM terminal unavailable: {:?}",err.kind()));
            4
        }
    }
}
pub(crate) fn worker(user: &str) -> Result<()> {
    unsafe extern "C" {
        fn getsockopt(fd: i32, level: i32, opt: i32, buf: *mut u32, len: *mut u32) -> i32;
        fn close_range(first: u32, last: u32, flags: u32) -> i32;
        fn unshare(flags: i32) -> i32;
        fn getuid() -> u32;
        fn geteuid() -> u32;
    }
    check(super::super::local_transport())?;
    for fd in [0, 1] {
        let mut cred = [0u32; 3];
        let mut n = 12;
        check(
            unsafe { getsockopt(fd, 1, 17, cred.as_mut_ptr(), &mut n) } == 0
                && n == 12
                && cred[..2] == [1, 0],
        )?;
    }
    let display = unsafe { UnixStream::from_raw_fd(0) };
    let reports = unsafe { UnixStream::from_raw_fd(1) };
    display.set_read_timeout(Some(Duration::from_secs(180)))?;
    display.set_write_timeout(Some(Duration::from_secs(4)))?;
    reports.set_read_timeout(Some(Duration::from_secs(8)))?;
    reports.set_write_timeout(Some(Duration::from_secs(4)))?;
    let profile=match std::env::var("UKE_LOCAL_WORKSPACE").as_deref() {Ok("1")=>1,Ok("2")=>2,_=>0};
    // PID 1 has already checked the local owner. /system may now be
    // visible only inside the private network or ADB mount namespace.
    let ram = super::super::workspace(user,profile)?;
    // No abstract control socket access, inherited device handles, or
    // installed filesystem in this worker.
    check(unsafe { close_range(3, u32::MAX, 0) == 0 && unshare(0x40000000) == 0 })?;
    let _root = super::super::enter(&ram)?;
    check(unsafe {
        getuid() == ram.uid
            && geteuid() == ram.uid
            && crate::prctl(4, 0usize, 0usize, 0usize, 0usize) == 0
    })?;
    interact(display, reports, Path::new("/"))
}

fn report(words: &[&str]) -> Result<String> {
    match words {
        ["uname", "-a"] | ["ip", "link"] | [_] if diag::command(words[0]).is_some() => {
            diag::report(diag::command(words[0]).ok_or_else(bad)?).ok_or_else(bad)
        }
        _ if crate::probes::valid_inspection(words) => {
            let mut query = vec!["inspect"];
            query.extend_from_slice(words);
            crate::probes::run(0, &query)
        }
        _ => Err(bad()),
    }
}
fn serve(mut sock: UnixStream) -> Result<()> {
    loop {
        let mut len = [0; 2];
        sock.read_exact(&mut len)?;
        let n = u16::from_be_bytes(len) as usize;
        check((1..=512).contains(&n))?;
        let mut query = vec![0; n];
        sock.read_exact(&mut query)?;
        let words = std::str::from_utf8(&query)
            .map_err(|_| bad())?
            .split('\t')
            .collect::<Vec<_>>();
        let data = report(&words).ok().filter(|s| s.len() < LIMIT);
        let size = data.as_ref().map_or(0, |s| s.len() + 1);
        sock.write_all(&(size as u32).to_be_bytes())?;
        if let Some(data) = data {
            sock.write_all(data.as_bytes())?
        }
    }
}
fn query(sock: &mut UnixStream, cmd: &str, args: &[&str]) -> Result<String> {
    let mut words = vec![cmd];
    words.extend_from_slice(args);
    check(words.iter().all(|s| !s.chars().any(char::is_control)))?;
    let req = words.join("\t");
    check(req.len() <= 512)?;
    sock.write_all(&(req.len() as u16).to_be_bytes())?;
    sock.write_all(req.as_bytes())?;
    let mut len = [0; 4];
    sock.read_exact(&mut len)?;
    let n = u32::from_be_bytes(len) as usize;
    check((1..=LIMIT).contains(&n))?;
    let mut data = vec![0; n - 1];
    sock.read_exact(&mut data)?;
    Ok(String::from_utf8(data).map_err(|_| bad())? + "\n")
}
impl Shell<'_> {
    pub(super) fn local_report(&mut self, cmd: &str, a: &[&str]) -> Option<Result<String>> {
        let sock = self.session.reports.as_mut()?;
        match cmd {
            "ukerec" if a == ["version"] => Some(Ok(format!("{}\n", crate::VERSION))),
            "ukerec" | "reboot" | "ssh-key" | "dmesg" | "jobs" => {
                Some(Err(io::Error::other("use the authorized serial console")))
            }
            _ if diag::command(cmd).is_some() || crate::probes::inspect_command(cmd, a) => {
                Some(query(sock, cmd, a))
            }
            _ => None,
        }
    }
}

// Background tasks have their own interpreter state, no probe socket,
// no aliases and no output redirections or file mutations.
#[derive(Default)]
struct Jobs {
    next: u32,
    tasks: BTreeMap<u32, thread::JoinHandle<Result<(u8, String)>>>,
}
impl Jobs {
    fn launch(&mut self, shell: &Shell<'_>, line: &str) -> Result<String> {
        check(self.tasks.len() < 4)?;
        for stage in parse(line)? {
            let cmd = stage.args[0].as_str();
            check(
                stage.output.is_none()
                    && (session::read_only(cmd)
                        || matches!(
                            cmd,
                            "sleep" | "sha512sum" | "b2sum" | "rg" | "fd" | "fmt" | "locate"
                        )),
            )?;
        }
        let root = shell.root.to_owned();
        let mut dir = shell.dir.clone();
        let line = line.to_owned();
        self.next = self.next.checked_add(1).ok_or_else(bad)?;
        let job = thread::Builder::new()
            .name("uke-ram-job".into())
            .spawn(move || {
                let mut session = Session::default();
                let mut worker = Shell {
                    root: &root,
                    dir: &mut dir,
                    session: &mut session,
                    ipc: None,
                };
                let out = worker.eval(&line)?;
                Ok((session.status, out))
            })?;
        self.tasks.insert(self.next, job);
        Ok(format!("[{}] started\n", self.next))
    }
    fn run(&mut self, shell: &mut Shell<'_>, line: &str) -> Result<String> {
        if shell.session.interactive() {
            return shell.eval(line);
        }
        let text = line.trim();
        if text == "jobs" {
            shell.session.status = 0;
            return Ok(self
                .tasks
                .iter()
                .map(|(id, t)| {
                    format!(
                        "[{id}] {}\n",
                        if t.is_finished() { "done" } else { "running" }
                    )
                })
                .collect());
        }
        if let Some(n) = text.strip_prefix("wait ") {
            let id = n.parse().map_err(|_| bad())?;
            let (status, answer) = self
                .tasks
                .remove(&id)
                .ok_or_else(bad)?
                .join()
                .map_err(|_| bad())??;
            shell.session.status = status;
            return Ok(answer);
        }
        if let Some(cmd) = text.strip_suffix('&').filter(|_| parse(text).is_err()) {
            shell.session.status = 0;
            return self.launch(shell, cmd);
        }
        if text == "help" {
            return Ok(format!("{}\nGrafit: READ_ONLY_COMMAND & | jobs | wait ID | exit\nPrivate RAM. Service commands and dmesg require serial.\n",HELP));
        }
        shell.eval(line)
    }
}

// Keep printable text and only ANSI colour/style sequences from RAM files.
// For example, a report cannot wipe scrollback or hide the next prompt.
fn visible_output(input: &str) -> String {
    let mut s = String::new();
    let mut it = input.chars().peekable();
    while let Some(c) = it.next() {
        if c == '\x1b' && it.next_if_eq(&'[').is_some() {
            let mut sgr = String::new();
            while sgr.len() < 48 && it.peek().is_some_and(|v| v.is_ascii_digit() || *v == ';') {
                sgr.push(it.next().unwrap());
            }
            if it.next_if(|v| matches!(v, '@'..='~')) == Some('m') {
                s.push_str("\x1b[");
                s.push_str(&sgr);
                s.push('m');
            }
        } else if !c.is_control() || matches!(c, '\t' | '\n') {
            s.push(c)
        }
    }
    s
}
fn interact(mut display: UnixStream, reports: UnixStream, root: &Path) -> Result<()> {
    let mut session = Session::default();
    session.reports = Some(reports);
    let mut shell = Shell {
        session: &mut session,
        root,
        dir: &mut String::new(),
        ipc: None,
    };
    let mut jobs = Jobs::default();
    let mut editor = crate::client::Editor::default();
    let mut input = Vec::new();
    let mut overflow = false;
    const PROMPT: &str = "\x1b[96m$\x1b[0m ";
    write!(display, "\0Uke Recovery · Rust · RAM  |  help\n{PROMPT}")?;
    let mut bytes = [0; 512];
    loop {
        let n = display.read(&mut bytes)?;
        if n == 0 {
            return Ok(());
        }
        for &k in &bytes[..n] {
            if k == 4 {
                return Ok(());
            }
            if overflow {
                if matches!(k, 3 | 10 | 13 | 21) {
                    overflow = false;
                }
                continue;
            }
            if input.len() >= 512 && matches!(k,32..=126|128..=255) {
                overflow = true;
                editor.save("");
                input.clear();
                write!(
                    display,
                    "\r\x1b[K512-byte limit. Input discarded. Press Enter.\n{PROMPT}"
                )?;
                continue;
            }
            if matches!(k, 10 | 13) {
                let Ok(line) = String::from_utf8(std::mem::take(&mut input)) else {
                    editor.save("");
                    write!(display, "\r\x1b[KInvalid UTF-8. Input discarded.\n{PROMPT}")?;
                    continue;
                };
                if line.trim() == "exit" && !shell.session.interactive() {
                    return Ok(());
                }
                let remember = crate::client::remember(&line) && !shell.session.interactive();
                editor.save(if remember || line.trim() == "history -c" {
                    &line
                } else {
                    ""
                });
                // Clear transient input before adding output to scrollback.
                write!(
                    display,
                    "\r\x1b[K{PROMPT}{}\n",
                    if remember { &line } else { "" }
                )?;
                if !line.trim().is_empty() {
                    let result = jobs.run(&mut shell, &line).unwrap_or_else(|e| {
                        shell.session.status = 1;
                        e.to_string()
                    });
                    if matches!(line.trim(), "clear" | "reset") && result == "\n".repeat(32) {
                        display.write_all(b"\x1b[2J\x1b[H")?;
                    } else if !result.is_empty() {
                        if shell.session.status != 0 {
                            display.write_all(b"\x1b[91m")?;
                        }
                        let visible = visible_output(&result);
                        writeln!(display, "{}\x1b[0m", visible.trim_end_matches('\n'))?;
                    }
                }
                write!(display, "{PROMPT}")?;
                continue;
            }
            let mut feedback = Vec::new();
            if !editor.key(k, &mut input, &mut feedback)? {
                if k < 32 {
                    continue;
                }
                let cursor = input.len().saturating_sub(editor.tail_bytes());
                input.insert(cursor, k);
            }
            if k == 12 {
                display.write_all(b"\x1b[2J\x1b[H")?;
            }
            if k == 9 && feedback.starts_with(b"\r\n") {
                display.write_all(&feedback)?;
            }
        }
        if let Ok(s) = std::str::from_utf8(&input) {
            let at = input.len().saturating_sub(editor.tail_bytes());
            if let Some(tail) = s.get(at..) {
                write!(
                    display,
                    "\r\x1b[K{PROMPT}{}\x1b[96m│\x1b[0m{}",
                    &s[..at],
                    tail
                )?;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn probe_gate_is_read_only() {
        assert_eq!(
            visible_output("a\x1b[2Jb\x1b[31mc\x1b[0m"),
            "ab\x1b[31mc\x1b[0m"
        );
        for words in [
            vec!["reboot"],
            vec!["ukerec", "wifi", "on"],
            vec!["lsblk", "/etc/shadow"],
            vec!["parted", "/dev/sda", "rm"],
            vec!["chmod", "600", "foo"],
            vec!["bash"],
        ] {
            assert!(report(&words).is_err());
        }
        assert_eq!(open(&mut Backend::default(), 1000, 1000), 9);
        let (server, mut caller) = UnixStream::pair().unwrap();
        let reader = thread::spawn(move || serve(server));
        assert!(query(&mut caller, "free", &["\treboot"]).is_err());
        assert!(query(&mut caller, "sh", &[]).is_err());
        assert!(query(&mut caller, "uname", &["-a"])
            .unwrap()
            .contains("\nLinux "));
        drop(caller);
        assert!(reader.join().unwrap().is_err());
    }
    #[test]
    fn jobs_only_allow_read_only_stages() {
        let mut jobs = Jobs::default();
        let mut sh = Shell {
            root: Path::new("/"),
            dir: &mut String::new(),
            session: &mut Session::default(),
            ipc: None,
        };
        for line in [
            "rm a &",
            "sleep 1; reboot &",
            "ls > a &",
            "echo x | ukerec &",
            "alias x=pwd &",
            "touch a &",
            "echo foo &&",
            "sleep 1; jobs &",
        ] {
            assert!(jobs.run(&mut sh, line).is_err(), "{line}");
        }
        for _ in 0..4 {
            assert!(jobs
                .run(&mut sh, "seq 3 | tail -n 1 &")
                .unwrap()
                .contains("started"))
        }
        assert_eq!(jobs.run(&mut sh, "jobs").unwrap().lines().count(), 4);
        assert!(jobs.run(&mut sh, "pwd &").is_err());
        assert_eq!(jobs.run(&mut sh, "wait 2").unwrap(), "3\n");
        assert!(jobs.run(&mut sh, "wait 2").is_err());
        assert_eq!(jobs.run(&mut sh, "echo '&'").unwrap(), "&\n");
    }
    #[test]
    fn grafit_session_keeps_state_and_bounds() {
        let (display, mut user) = UnixStream::pair().unwrap();
        let (_server, reports) = UnixStream::pair().unwrap();
        let dir = std::env::temp_dir().join(format!("uke-terminal-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let root = dir.clone();
        let worker = thread::spawn(move || interact(display, reports, &root));
        user.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        user.write_all(b"mkdir logs\rcd logs\rpwd\r\x1b[A\rprintf 'one two three\\n' > test\rcat test | fmt -w 8\rrename test demo test\rfd '^demo$'\rlocate demo\rrg -in TWO .\rsha512s\t demo\rprintf '\\e[32mOK\\e[0m'\rseq 4 | tail -n 1 &\rjobs\rwait 1\rukerec wifi on\rhistory\rexit\r").unwrap();
        let mut out = String::new();
        user.read_to_string(&mut out).unwrap();
        worker.join().unwrap().unwrap();
        assert!(out.starts_with("\0Uke Recovery"));
        assert!(out.matches("\n/logs\x1b").count() >= 2, "{out}");
        for text in [
            "one two\nthree",
            "/logs/demo:1:one two three",
            "  demo",
            "\x1b[32mOK\x1b[0m",
            "[1] started",
            "\n4\x1b[0m",
            "use the authorized serial console",
            "1 pwd",
        ] {
            assert!(out.contains(text), "{text}: {out}");
        }
        assert!(!out.contains("wifi on"));
        fs::remove_dir_all(dir).unwrap();
    }
}

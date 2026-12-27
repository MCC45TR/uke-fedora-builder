// SPDX-License-Identifier: MIT
// Offline extension of ../image/rescue-admin-policy.sh. No NSS, PAM modules,
// shell, or sudo binary from the installed (potentially damaged) filesystem.
use std::{
    ffi::{c_char, c_int, c_void, CStr},
    fs,
    os::unix::fs::MetadataExt,
    path::Path,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[link(name = "crypt")]
unsafe extern "C" {
    fn crypt_ra(
        key: *const c_char,
        setting: *const c_char,
        data: *mut *mut c_void,
        size: *mut c_int,
    ) -> *mut c_char;
    fn explicit_bzero(p: *mut c_void, n: usize);
    fn free(p: *mut c_void);
}

struct Private(Vec<u8>);
impl Drop for Private {
    fn drop(&mut self) {
        unsafe { explicit_bzero(self.0.as_mut_ptr().cast(), self.0.capacity()) }
    }
}
fn verify(key: &CStr, hash: &str) -> bool {
    if key.to_bytes().is_empty()
        || key.to_bytes().len() > 256
        || hash.len() > 1024
        || hash.len() < 10
        || !["$y$", "$6$", "$5$"].iter().any(|p| hash.starts_with(p))
        || !hash
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"./$=,+_-".contains(&b))
    {
        return false;
    }
    let mut setting = Private(Vec::with_capacity(hash.len() + 1));
    setting.0.extend_from_slice(hash.as_bytes());
    setting.0.push(0);
    let mut buf = std::ptr::null_mut();
    let mut size = 0;
    unsafe {
        let out = crypt_ra(key.as_ptr(), setting.0.as_ptr().cast(), &mut buf, &mut size);
        let ok = if out.is_null() {
            false
        } else {
            let got = CStr::from_ptr(out).to_bytes();
            got.len() == hash.len()
                && got
                    .iter()
                    .zip(hash.bytes())
                    .fold(0u8, |d, (a, b)| d | (a ^ b))
                    == 0
        };
        if !buf.is_null() {
            explicit_bzero(buf, size.max(0) as usize);
            free(buf)
        }
        ok
    }
}
fn safe(path: &Path, dir: bool) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| {
        m.uid() == 0
            && m.mode() & 0o022 == 0
            && if dir {
                m.is_dir()
            } else {
                m.is_file() && m.nlink() == 1 && m.len() <= 1_048_576
            }
    })
}
fn read(etc: &Path, name: &str) -> Option<Private> {
    let p = etc.join(name);
    safe(&p, false)
        .then(|| fs::read(p).ok().map(Private))
        .flatten()
}
fn content(data: &Private) -> Option<&str> {
    std::str::from_utf8(&data.0)
        .ok()
        .filter(|s| !s.contains('\0'))
}

// Only the Fedora local unconditional wheel policy is understood. Refuse
// aliases, changes to authentication, other grants/denials and any drop-ins.
fn sudoers(s: &str) -> bool {
    let mut wheel = 0;
    for line in s.lines().map(str::trim) {
        if line.is_empty()
            || line == "#includedir /etc/sudoers.d"
            || line == "@includedir /etc/sudoers.d"
        {
            continue;
        }
        if line.starts_with('#')
            && !line[1..].trim_start().starts_with("include")
            && !line.as_bytes().get(1).is_some_and(u8::is_ascii_digit)
        {
            continue;
        }
        let fields: Vec<_> = line.split_whitespace().collect();
        match &fields[..] {
            ["%wheel", "ALL=(ALL)" | "ALL=(ALL:ALL)", "ALL"] => wheel += 1,
            ["root", "ALL=(ALL)" | "ALL=(ALL:ALL)", "ALL"] => (),
            ["Defaults", "!visiblepw"
            | "always_set_home"
            | "match_group_by_gid"
            | "always_query_group_plugin"
            | "env_reset"] => (),
            ["Defaults", "env_keep" | "secure_path", "=" | "+=", ..]
                if !line.contains([',', '\\', ';']) =>
            {
                ()
            }
            _ => return false,
        }
    }
    wheel == 1
}
fn one<'a>(text: &'a str, name: &str, fields: usize) -> Option<Vec<&'a str>> {
    let mut lines = text.lines().filter(|l| l.split(':').next() == Some(name));
    let row: Vec<_> = lines.next()?.split(':').collect();
    (lines.next().is_none() && row.len() == fields).then_some(row)
}
fn eligible<'a>(
    passwd: &str,
    group: &str,
    shadow: &'a str,
    user: &str,
    day: u64,
) -> Option<&'a str> {
    if user.is_empty()
        || user.len() > 64
        || user.starts_with('-')
        || !user
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return None;
    }
    let p = one(passwd, user, 7)?;
    let w = one(group, "wheel", 4)?;
    let s = one(shadow, user, 9)?;
    let uid = p[2].parse::<u32>().ok()?;
    let primary = p[3].parse::<u32>().ok()?;
    let wheel = w[2].parse::<u32>().ok()?;
    if !(1000..65534).contains(&uid)
        || p[1] != "x"
        || !matches!(
            p[6],
            "/bin/bash"
                | "/usr/bin/bash"
                | "/bin/fish"
                | "/usr/bin/fish"
                | "/bin/zsh"
                | "/usr/bin/zsh"
                | "/bin/sh"
                | "/usr/bin/sh"
        )
        || passwd
            .lines()
            .filter(|l| l.split(':').nth(2).and_then(|v| v.parse::<u32>().ok()) == Some(uid))
            .count()
            != 1
        || (primary != wheel && !w[3].split(',').any(|m| m == user))
        || !s[1].starts_with('$')
    {
        return None;
    }
    let changed = s[2].parse::<u64>().ok()?;
    if changed == 0
        || changed > day
        || (!s[7].is_empty() && day >= s[7].parse().ok()?)
        || (!s[4].is_empty() && day >= changed.checked_add(s[4].parse().ok()?)?)
    {
        return None;
    }
    Some(s[1])
}
pub fn admins(root: &Path, login: Option<(&str, &CStr)>) -> Option<Vec<String>> {
    let etc = root.join("etc");
    let drops = etc.join("sudoers.d");
    if !safe(root, true)
        || !safe(&etc, true)
        || !safe(&drops, true)
        || fs::read_dir(drops).ok()?.next().is_some()
        || !sudoers(content(&read(&etc, "sudoers")?)?)
    {
        return None;
    }
    let p = read(&etc, "passwd")?;
    let g = read(&etc, "group")?;
    let s = read(&etc, "shadow")?;
    let (p, g, s) = (content(&p)?, content(&g)?, content(&s)?);
    let day = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs() / 86400;
    if day < 20000 {
        return None;
    }
    let mut users = Vec::new();
    for user in p.lines().filter_map(|l| l.split(':').next()) {
        if let Some(hash) = eligible(p, g, s, user, day) {
            if login.is_none_or(|(name, key)| name == user && verify(key, hash)) {
                users.push(user.to_owned())
            }
        }
    }
    Some(users)
}

#[derive(Default)]
pub struct Limit {
    fails: u8,
    until: Option<Instant>,
}
impl Limit {
    pub fn wait(&self, now: Instant) -> u32 {
        self.until
            .and_then(|t| t.checked_duration_since(now))
            .map_or(0, |d| d.as_secs_f64().ceil() as u32)
    }
    pub fn attempt(&mut self, now: Instant, check: impl FnOnce() -> bool) -> bool {
        if self.wait(now) > 0 {
            return false;
        }
        if check() {
            self.fails = 0;
            return true;
        }
        self.fails += 1;
        if self.fails == 5 {
            self.until = Some(now + Duration::from_secs(30));
            self.fails = 0
        }
        false
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn lock() {
        let t = Instant::now();
        let mut l = Limit::default();
        for _ in 0..5 {
            assert!(!l.attempt(t, || false))
        }
        assert!(!l.attempt(t + Duration::from_secs(29), || panic!()));
        assert!(l.attempt(t + Duration::from_secs(30), || true));
    }
    #[test]
    fn policy() {
        let grant = "%wheel ALL=(ALL) ALL";
        assert!(sudoers(grant));
        for extra in [
            "a ALL=!ALL",
            "Defaults !authenticate",
            "@include /tmp/x",
            "#include /x",
            "%wheel ALL=(ALL) ALL",
        ] {
            assert!(!sudoers(&format!("{grant}\n{extra}")))
        }
        let p = "a:x:1000:1000::/home/a:/bin/bash";
        let g = "wheel:x:10:a";
        let s = "a:$y$hash:20000:0:99:7::20100:";
        assert!(eligible(p, g, s, "a", 20001).is_some());
        for bad in [
            "a:!:20000::::::",
            "a::20000::::::",
            "a:$y$h:0::::::",
            "a:$y$h:20000::1::::",
            "a:$y$h:20000:::::20001:",
        ] {
            assert!(eligible(p, g, bad, "a", 20001).is_none())
        }
        assert!(eligible(p, "wheel:x:10:", s, "a", 20001).is_none());
        assert!(eligible(p, g, &format!("{s}\n{s}"), "a", 20001).is_none());
    }
    #[test]
    fn password() {
        let hash = include_str!("test-hash").trim();
        assert!(verify(c"test-input", hash));
        assert!(!verify(c"wrong", hash));
        assert!(!verify(c"", hash));
    }
}

#[cfg(test)]
#[test]
#[ignore = "runs in a private user namespace"]
fn installed_policy() {
    let base = std::env::temp_dir().join(format!("uke-installed-{}", std::process::id()));
    let etc = base.join("etc");
    fs::create_dir(&base).unwrap();
    fs::create_dir(&etc).unwrap();
    fs::create_dir(etc.join("sudoers.d")).unwrap();
    fs::write(etc.join("passwd"), "a:x:1000:1000::/home/a:/usr/bin/fish\n").unwrap();
    fs::write(etc.join("group"), "wheel:x:10:a\n").unwrap();
    fs::write(etc.join("sudoers"),"Defaults env_reset\nroot ALL=(ALL) ALL\n%wheel ALL=(ALL) ALL\n#includedir /etc/sudoers.d\n").unwrap();
    let shadow = etc.join("shadow");
    fs::write(
        &shadow,
        format!(
            "a:{}:20000:0:99999:7:::\n",
            include_str!("test-hash").trim()
        ),
    )
    .unwrap();
    let login = || admins(&base, Some(("a", c"test-input")));
    assert_eq!(login().unwrap(), ["a"]);
    assert!(admins(&base, Some(("a", c"bad"))).unwrap().is_empty());
    let drop = etc.join("sudoers.d/deny");
    fs::write(&drop, "a ALL=!ALL").unwrap();
    assert!(login().is_none());
    fs::remove_file(drop).unwrap();
    fs::rename(&shadow, base.join("real")).unwrap();
    std::os::unix::fs::symlink("../real", &shadow).unwrap();
    assert!(login().is_none());
    fs::remove_dir_all(base).unwrap();
}

// Only a salted verifier crosses the boundary into the installed system.
pub(super) fn mobile_verifier(key: &CStr, mut write: impl FnMut(&[u8]) -> bool) -> bool {
    unsafe extern "C" {
        fn crypt_gensalt_rn(prefix: *const c_char, count: usize,
            random: *const c_char, len: c_int, buf: *mut c_char, size: c_int) -> *mut c_char;
    }
    let bytes = key.to_bytes();
    if !(12..=256).contains(&bytes.len()) || bytes.iter().any(|b| b.is_ascii_control() || *b==b':') {
        return false;
    }
    let mut salt = [0; 192];
    let mut buf = std::ptr::null_mut();
    let mut size = 0;
    unsafe {
        if crypt_gensalt_rn(c"$y$".as_ptr(), 0, std::ptr::null(), 0,
            salt.as_mut_ptr(), salt.len() as c_int).is_null() {return false}
        let out = crypt_ra(key.as_ptr(), salt.as_ptr(), &mut buf, &mut size);
        let private = (!out.is_null()).then(||Private(CStr::from_ptr(out).to_bytes().to_vec()));
        if !buf.is_null() {
            explicit_bzero(buf, size.max(0) as usize);
            free(buf);
        }
        private.as_ref().and_then(content).is_some_and(|hash|
            hash.starts_with("$y$") && hash.len() < 192 && verify(key,hash) && write(hash.as_bytes()))
    }
}

pub(super) fn fresh_accounts(root: &Path, name: &str) -> Option<()> {
    let etc = root.join("etc");
    if !admins(root,None)?.is_empty() {return None}
    let p = read(&etc,"passwd")?;
    let g = read(&etc,"group")?;
    let s = read(&etc,"shadow")?;
    let mut root_found=false;
    for line in content(&p)?.lines() {
        let mut cols=line.split(':');
        let user=cols.next()?;
        let uid=cols.nth(1)?.parse::<u32>().ok()?;
        if user==name || uid>=1000 && !(uid==65534 && user=="nobody") {return None}
        if uid==0 {
            if user!="root" || root_found {return None}
            root_found=true;
        }
    }
    let g=content(&g)?;
    let s=content(&s)?;
    let taken=|line: &str|line.split(':').next()==Some(name);
    (root_found && !g.lines().any(taken) && !s.lines().any(taken)
        && g.lines().any(|l|l.starts_with("wheel:"))
        && s.lines().any(|l|l.starts_with("root:!") || l.starts_with("root:*"))).then_some(())
}

#[test]
fn mobile_salted_verifier() {
    for pass in [c"",c"short",c"12345678901:",c"12345678901\n"] {
        assert!(!mobile_verifier(pass, |_|panic!()));
    }
    let mut a=Vec::new();
    assert!(mobile_verifier(c"test-1234567",|h|{a.extend_from_slice(h);true}));
    assert!(mobile_verifier(c"test-1234567",|h|h!=a));
}

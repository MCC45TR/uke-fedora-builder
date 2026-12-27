// SPDX-License-Identifier: MIT
//! A bounded, non-secret UI record. Uses the same mount lock and refusal
//! state as the boot journal. No account, key, session or target survives.
use super::*;
use std::io::Write;
type Issue = &'static str;
const SIZE: usize = 96;
#[repr(C)]
#[derive(Default, Debug, PartialEq, Clone)]
struct Prefs {
    v: [i32; 16],
    lang: [u8; 24],
}

impl Prefs {
    fn valid(&self) -> bool {
        let v = self.v;
        (6..=12).contains(&v[0])
            && matches!(v[2], 0 | 30 | 60 | 120 | 300)
            && matches!(v[3], 60 | 90 | 180)
            && (0..16).contains(&v[10])
            && matches!(v[11], 0 | 15 | 30 | 60 | 120 | 300)
            && matches!(v[12], -1 | 5..=100)
            && (0..=3).contains(&v[13])
            && (0..=8).contains(&v[14])
            // Bit 0 remains read-only MTP. Bit 1 requests an ADB listener
            // only after touchscreen login. It grants no host access.
            && (0..=3).contains(&v[6])
            && [1, 4, 5, 7, 8, 9, 15]
                .iter()
                .all(|&i| matches!(v[i], 0 | 1))
            && self.lang.iter().position(|&b| b == 0).is_some_and(|n| {
                n >= 2
                    && self.lang[..n]
                        .iter()
                        .all(|b| b.is_ascii_alphabetic() || b"_@-".contains(b))
                    && self.lang[n..].iter().all(|&b| b == 0)
            })
    }
    fn encode(&self) -> [u8; SIZE] {
        let mut a = [0u8; SIZE];
        a[..4].copy_from_slice(b"URP1");
        for (i, n) in self.v.iter().enumerate() {
            a[4 + i * 4..8 + i * 4].copy_from_slice(&n.to_le_bytes());
        }
        a[68..92].copy_from_slice(&self.lang);
        let crc = crate::partition::checksum(&a[..92]);
        a[92..].copy_from_slice(&crc.to_le_bytes());
        a
    }
    fn decode(a: &[u8; SIZE]) -> Result<Self, Issue> {
        let mut p = Self::default();
        for (i, n) in p.v.iter_mut().enumerate() {
            *n = i32::from_le_bytes(a[4 + i * 4..8 + i * 4].try_into().unwrap());
        }
        p.lang.copy_from_slice(&a[68..92]);
        (p.valid() && p.encode() == *a)
            .then_some(p)
            .ok_or("invalid settings")
    }
}
fn exchange(dir: &Path, uid: u32, p: &mut Prefs, save: bool) -> Result<(), Issue> {
    let dev = dir.symlink_metadata().map_err(|_| "settings root")?.dev();
    let path = dir.join("settings.bin");
    let safe = |m: &fs::Metadata| {
        m.is_file()
            && m.uid() == uid
            && m.dev() == dev
            && m.nlink() == 1
            && m.mode() & 0o7777 == 0o600
    };
    let exists = match path.symlink_metadata() {
        Ok(m) if safe(&m) && m.len() == SIZE as u64 => true,
        Err(e) if e.kind() == io::ErrorKind::NotFound => false,
        _ => return Err("unsafe settings"),
    };
    if !save {
        if !exists {
            return Err("missing");
        }
        let mut buf = [0; SIZE];
        let mut file = OpenOptions::new()
            .read(true)
            .custom_flags(NOFOLLOW | 0o4000)
            .open(&path)
            .map_err(|_| "open settings")?;
        if !file
            .metadata()
            .is_ok_and(|m| safe(&m) && m.len() == SIZE as u64)
        {
            return Err("settings changed");
        }
        file.read_exact(&mut buf).map_err(|_| "short settings")?;
        *p = Prefs::decode(&buf)?;
        return Ok(());
    }
    if !p.valid() || free_bytes(dir) < 4 * FILE_SIZE as u64 {
        return Err("settings refused");
    }
    let tmp = dir.join(".settings.new");
    if let Ok(m) = tmp.symlink_metadata() {
        if !safe(&m) || m.len() > SIZE as u64 {
            return Err("unsafe temporary file");
        }
        fs::remove_file(&tmp).map_err(|_| "stale temporary file")?;
    }
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .custom_flags(NOFOLLOW)
        .open(&tmp)
        .map_err(|_| "create settings")?;
    file.write_all(&p.encode())
        .and_then(|_| file.sync_all())
        .map_err(|_| "sync settings")?;
    fs::rename(tmp, path)
        .and_then(|_| File::open(dir)?.sync_all())
        .map_err(|_| "publish settings")
}
#[no_mangle]
extern "C" fn recovery_preferences(b: &mut crate::Backend, p: &mut Prefs, save: bool) -> i32 {
    if std::process::id() != 1
        || save
            && (!b.touched
                || b.guest_active
                || !b.preferences_session()
                || b.layout_frozen
                || b.provision_media)
    {
        return -1;
    }
    let mut state = LOG.lock().unwrap_or_else(|e| e.into_inner());
    let Some(s) = state.as_mut().filter(|s| !s.disabled) else {
        return -1;
    };
    let Some(device) = persist_device(Path::new("/sys/class/block")) else {
        return -1;
    };
    match with_mounted(&device, |root| {
        let dev = root
            .symlink_metadata()
            .map_err(|_| "settings device")?
            .dev();
        let dir = private_dir(root, DIR, 0, dev)?;
        Ok(exchange(&dir, 0, p, save))
    }) {
        Ok(Ok(())) => 0,
        Ok(Err("missing")) => 1,
        Err(e) => {
            if !retryable(e) {
                s.disabled = true;
            }
            -1
        }
        _ => -1,
    }
}
#[test]
fn preferences_restart_and_corruption() {
    let mut p = Prefs {
        v: [9, 1, 30, 90, 1, 1, 0, 0, 0, 1, 11, 60, 41, 2, 6, 0],
        ..Prefs::default()
    };
    p.lang[..5].copy_from_slice(b"pt_BR");
    let dir = std::env::temp_dir().join(format!("grafit-prefs-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    let uid = dir.metadata().unwrap().uid();
    exchange(&dir, uid, &mut p, true).unwrap();
    let mut q = Prefs::default();
    exchange(&dir, uid, &mut q, false).unwrap();
    assert_eq!(p, q);
    q.v[6]=3;
    assert_eq!(Prefs::decode(&q.encode()).unwrap(),q);
    q.v[6]=4;
    assert!(!q.valid());
    q.v[6]=0;
    let path = dir.join("settings.bin");
    q.v[0] = 13;
    assert!(exchange(&dir, uid, &mut q, true).is_err());
    let mut data = p.encode();
    data[4] ^= 1;
    fs::write(&path, data).unwrap();
    assert!(exchange(&dir, uid, &mut q, false).is_err());
    fs::remove_file(&path).unwrap();
    std::os::unix::fs::symlink("private", &path).unwrap();
    assert!(exchange(&dir, uid, &mut p, true).is_err());
    assert!(!dir.join("private").exists());
    fs::remove_dir_all(dir).unwrap();
}

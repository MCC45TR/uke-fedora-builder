// SPDX-License-Identifier: MIT
// Recovery NetworkManager client. SSIDs and profile names never identify a connection for
// activation or deletion. Select an observed BSSID and a NetworkManager UUID.
use std::{
    io::{self, Write},
    net::Ipv4Addr,
    process::{Command, Stdio},
};

// NetworkManager's passwd-file parser unescapes backslashes and trims
// unescaped whitespace. Encode directly into the anonymous pipe.
fn write_psk(mut out: impl Write, key: &str) -> io::Result<()> {
    out.write_all(b"802-11-wireless-security.psk:")?;
    for byte in key.bytes() {
        match byte {
            b' ' => out.write_all(br"\040")?,
            b'\\' => out.write_all(br"\\")?,
            _ => out.write_all(&[byte])?,
        }
    }
    out.write_all(b"\n")
}

fn nm(args: &[&str], password: Option<&str>) -> io::Result<String> {
    let mut child = Command::new("/usr/bin/nmcli")
        .env_clear()
        .env("LC_ALL", "C.UTF-8")
        .args(["--colors", "no", "--wait", "25", "-t", "-e", "no"])
        .args(args)
        .stdin(if password.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let sent = if let Some(key) = password {
        write_psk(child.stdin.take().unwrap(), key)
    } else {
        Ok(())
    };
    let result = child.wait_with_output()?;
    sent?;
    if !result.status.success() {
        return Err(io::Error::other("NetworkManager request failed"));
    }
    String::from_utf8(result.stdout).map_err(|_| io::ErrorKind::InvalidData.into())
}

fn mac(value: &str) -> bool {
    value.len() == 17
        && value.bytes().enumerate().all(|(i, c)| {
            if i % 3 == 2 {
                c == b':'
            } else {
                c.is_ascii_hexdigit()
            }
        })
}
fn uuid(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(i, c)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                c == b'-'
            } else {
                c.is_ascii_hexdigit()
            }
        })
}

struct Ap<'a> {
    mac: &'a str,
    ssid: String,
    freq: u16,
    signal: u8,
    security: &'a str,
    active: bool,
    device: &'a str,
}

impl<'a> Ap<'a> {
    fn parse(row: &'a str) -> Option<Self> {
        // Only the final field contains ':'. Decode the SSID after framing.
        let mut fields = row.splitn(7, ':');
        let hex = fields.next()?;
        if !(2..=64).contains(&hex.len())
            || hex.len() % 2 != 0
            || !hex.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return None;
        }
        let bytes = (0..hex.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).ok())
            .collect::<Option<Vec<_>>>()?;
        let ssid = String::from_utf8(bytes).ok()?;
        if ssid
            .chars()
            .any(|c| c.is_control() || matches!(c,'\u{2028}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
        {
            return None;
        }
        let raw = fields.next()?;
        let freq = raw.strip_suffix(" MHz").unwrap_or(raw).parse().ok()?;
        let signal = fields.next()?.parse().ok()?;
        let security = match fields.next()? {
            "" | "--" => "OPEN",
            s => s,
        };
        let active = match fields.next()? {
            "yes" => true,
            "no" => false,
            _ => return None,
        };
        let device = fields.next()?;
        let bssid = fields.next()?;
        if !mac(bssid)
            || freq == 0
            || signal > 100
            || device.is_empty()
            || device.len() > 15
            || !device
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
            || security.len() > 64
            || !security
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b" .-".contains(&c))
        {
            return None;
        }
        Some(Self {
            mac: bssid,
            ssid,
            freq,
            signal,
            security,
            active,
            device,
        })
    }
    fn row(&self, saved: bool) -> String {
        format!(
            "{}\t{}\t{}\t{}\t{}\t{}\t{}\n",
            self.mac,
            self.ssid,
            self.freq,
            self.signal,
            self.security,
            u8::from(self.active),
            u8::from(saved)
        )
    }
    fn saved<'b>(&self, profiles: &'b [Profile<'_>]) -> Option<&'b str> {
        profiles
            .iter()
            .find(|p| {
                p.ssid == self.ssid
                    && (p.bssid.is_empty() || p.bssid.eq_ignore_ascii_case(self.mac))
                    && match p.band {
                        "" => true,
                        "a" => self.freq >= 4900,
                        "bg" => self.freq < 2500,
                        _ => false,
                    }
                    && match p.key {
                        "" => self.security == "OPEN",
                        "sae" => self.security.contains("WPA3"),
                        "wpa-psk" => {
                            self.security.contains("WPA2") && !self.security.contains("802.1X")
                        }
                        "owe" => self.security == "OWE",
                        "wpa-eap" | "wpa-eap-suite-b-192" => {
                            self.security.contains("802.1X") || self.security.contains("EAP")
                        }
                        _ => false,
                    }
            })
            .map(|p| p.id)
    }
}

struct Profile<'a> {
    id: &'a str,
    ssid: &'a str,
    bssid: &'a str,
    band: &'a str,
    key: &'a str,
}
fn parse_profiles(data: &str) -> Vec<Profile<'_>> {
    data.split("\n\n")
        .filter_map(|block| {
            let mut lines = block.lines();
            let id = lines.next()?.strip_prefix("connection.uuid:")?;
            let ssid = lines.next()?.strip_prefix("802-11-wireless.ssid:")?;
            let bssid = lines.next()?.strip_prefix("802-11-wireless.bssid:")?;
            let band = lines.next()?.strip_prefix("802-11-wireless.band:")?;
            let key = lines
                .next()
                .unwrap_or("802-11-wireless-security.key-mgmt:")
                .strip_prefix("802-11-wireless-security.key-mgmt:")?;
            (uuid(id) && lines.next().is_none()).then_some(Profile {
                id,
                ssid,
                bssid,
                band,
                key,
            })
        })
        .collect()
}
fn profiles() -> io::Result<String> {
    let list = nm(&["-f", "UUID,TYPE,FILENAME", "connection", "show"], None)?;
    let fields = concat!(
        "connection.uuid,802-11-wireless.ssid,802-11-wireless.bssid,",
        "802-11-wireless.band,802-11-wireless-security.key-mgmt"
    );
    let mut args = vec!["-f", fields, "connection", "show"];
    for line in list.lines() {
        let mut fields = line.splitn(3, ':');
        let id = fields.next().unwrap_or_default();
        if uuid(id)
            && fields.next() == Some("802-11-wireless")
            && fields
                .next()
                .is_some_and(|path| path.starts_with("/etc/") || path.starts_with("/usr/"))
        {
            args.extend(["uuid", id]);
        }
    }
    if args.len() == 4 {
        return Ok(String::new());
    }
    nm(&args, None)
}
fn networks(rescan: bool) -> io::Result<String> {
    nm(
        &[
            "-f",
            "SSID-HEX,FREQ,SIGNAL,SECURITY,ACTIVE,DEVICE,BSSID",
            "device",
            "wifi",
            "list",
            "--rescan",
            if rescan { "yes" } else { "no" },
        ],
        None,
    )
}
fn radio_ready(rows:&str)->io::Result<()> {
    let mut reason=io::ErrorKind::NotFound;
    for row in rows.lines() {
        let Some(state)=row.strip_prefix("wifi:") else { continue };
        reason=match state {
            "unmanaged"=>io::ErrorKind::Unsupported,
            "unavailable"|"unknown"|""=>io::ErrorKind::WouldBlock,
            _=>return Ok(())
        };
    }
    Err(reason.into())
}
fn initial_scan(automatic:bool)->io::Result<String> {
    // NetworkManager starts with a new cache. Firmware and wpa_supplicant
    // can register the interface after the system bus reports NM is up.
    let until=std::time::Instant::now()+std::time::Duration::from_secs(10);
    loop {
        let state=nm(&["-f","TYPE,STATE","device","status"],None)?;
        match radio_ready(&state){
            Ok(())=>break,
            Err(e) if std::time::Instant::now()>=until=>return Err(e),
            _=>std::thread::sleep(std::time::Duration::from_millis(400)),
        }
    }
    if automatic {
        // Prefer the scan NetworkManager already triggers on device arrival.
        for delay in [0, 250, 500, 750] {
            std::thread::sleep(std::time::Duration::from_millis(delay));
            let rows=networks(false)?;
            if !scan_rows(&rows,"").is_empty(){return Ok(rows);}
        }
    }
    let mut rows=networks(true)?;
    if rows.is_empty(){
        for _ in 0..6 {
            std::thread::sleep(std::time::Duration::from_millis(500));
            rows=networks(false)?;
            if !rows.is_empty(){break;}
        }
    }
    Ok(rows)
}
#[test]
fn wait_for_real_wifi_device(){
    assert!(radio_ready("wifi-p2p:disconnected\nethernet:connected").is_err());
    assert!(radio_ready("wifi:unmanaged").is_err());
    assert!(radio_ready("wifi:unavailable").is_err());
    assert!(radio_ready("wifi:disconnected").is_ok());
    assert!(radio_ready("wifi:connected").is_ok());
}
// Fedora keeps its timestamps outside the profiles. Only import bounded
// UUID/time pairs into the new namespace, never leases or machine secrets.
pub(super) fn history() -> Option<String> {
    use std::os::unix::fs::MetadataExt;
    let path=std::path::Path::new("/system/var/lib/NetworkManager/timestamps");
    if path.canonicalize().ok()?!=path{return None;}
    let m=path.symlink_metadata().ok()?;
    if !m.is_file() || m.uid()!=0 || m.mode()&0o022!=0 || m.len()>65536 {return None;}
    let raw=std::fs::read_to_string(path).ok()?;
    let now=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?.as_secs();
    timestamps(&raw,now)
}
fn timestamps(raw:&str,now:u64)->Option<String>{
    let mut section=false;
    let mut out=String::new();
    for row in raw.lines(){
        if row.starts_with('['){section=row=="[timestamps]";continue;}
        if !section{continue;}
        let Some((id,t))=row.split_once('=') else {continue};
        if uuid(id) && t.parse::<u64>().is_ok_and(|n|n>0&&n<=now){
            out.push_str(&format!("{id}={t}\n"));
        }
    }
    (!out.is_empty()).then(||format!("[timestamps]\n{out}"))
}
fn last_profile(data:&str)->Option<&str>{
    data.lines().filter_map(|row|{
        let mut fields=row.split(':');
        let (id,time,auto)=(fields.next()?,fields.next()?.parse::<u64>().ok()?,fields.next()?);
        (uuid(id)&&time>0&&auto=="yes"&&fields.next().is_none()).then_some((time,id))
    }).max().map(|v|v.1)
}
pub fn first_scan() -> io::Result<String> {
    let rows=initial_scan(true)?;
    let saved=profiles().unwrap_or_default();
    if !rows.lines().filter_map(Ap::parse).any(|a|a.active) {
        let recent=nm(&["-f","UUID,TIMESTAMP,AUTOCONNECT","connection","show"],None).unwrap_or_default();
        let known=parse_profiles(&saved);
        let eligible=recent.lines().filter(|row|known.iter().any(|p|row.split(':').next()==Some(p.id)
            &&matches!(p.key,"sae"|"wpa-psk"))).collect::<Vec<_>>().join("\n");
        if let Some(id)=last_profile(&eligible){
            let target:Vec<_>=known.into_iter().filter(|p|p.id==id).collect();
            if let Some(ap)=rows.lines().filter_map(Ap::parse).filter(|a|a.saved(&target)==Some(id)).max_by_key(|a|a.signal){
                if activate(&ap,Some(id),"",false,nm).is_ok(){
                    if let Ok(fresh)=networks(false){return Ok(scan_rows(&fresh,&saved));}
                }
            }
        }
    }
    Ok(scan_rows(&rows,&saved))
}
#[test]
fn only_timestamped_enabled_profiles(){
    let id="12345678-1234-1234-1234-123456789abc";
    let raw=format!("[timestamps]\n{id}=70\nBAD=9\n{id}=101\n[other]\n{id}=1\n");
    assert_eq!(timestamps(&raw,100),Some(format!("[timestamps]\n{id}=70\n")));
    assert_eq!(last_profile(&format!("{id}:9:no\nBAD:42:yes")),None);
    assert_eq!(last_profile(&format!("{id}:9:yes")),Some(id));
}
pub fn scan(rescan: bool) -> io::Result<String> {
    let data = if rescan {initial_scan(false)?} else {networks(false)?};
    let stored = profiles().unwrap_or_default();
    Ok(scan_rows(&data, &stored))
}

fn scan_rows(data: &str, stored: &str) -> String {
    let known = parse_profiles(stored);
    data.lines()
        .filter_map(Ap::parse)
        .take(64)
        .map(|ap| ap.row(ap.saved(&known).is_some()))
        .collect()
}

pub fn connect(bssid: &str, password: &str, save: bool) -> io::Result<()> {
    if !mac(bssid) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let data = networks(false)?;
    let ap = data
        .lines()
        .filter_map(Ap::parse)
        .find(|ap| ap.mac.eq_ignore_ascii_case(bssid))
        .ok_or(io::ErrorKind::NotFound)?;
    let stored = profiles()?;
    let known = parse_profiles(&stored);
    activate(&ap, ap.saved(&known), password, save, nm)
}

fn activate(
    ap: &Ap<'_>,
    saved: Option<&str>,
    password: &str,
    save: bool,
    mut run: impl FnMut(&[&str], Option<&str>) -> io::Result<String>,
) -> io::Result<()> {
    let up = |id| {
        [
            "connection",
            "up",
            "uuid",
            id,
            "ifname",
            ap.device,
            "ap",
            ap.mac,
        ]
    };
    if let Some(id) = saved.filter(|_| password.is_empty()) {
        return run(&up(id), None).map(|_| ());
    }
    let key = match ap.security {
        "OPEN" if password.is_empty() => None,
        "OWE" if password.is_empty() => Some("owe"),
        "WPA3" | "WPA2 WPA3" if (1..=63).contains(&password.len()) => Some("sae"),
        "WPA2" | "WPA1 WPA2" | "WPA2 WPA3"
            if (8..=63).contains(&password.len())
                || (password.len() == 64 && password.bytes().all(|c| c.is_ascii_hexdigit())) =>
        {
            Some("wpa-psk")
        }
        _ => return Err(io::ErrorKind::InvalidInput.into()),
    };
    if password.chars().any(char::is_control) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let id = std::fs::read_to_string("/proc/sys/kernel/random/uuid")?;
    let id = id.trim();
    if !uuid(id) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let name = format!("Uke Recovery {}", ap.ssid);
    let mut add = vec![
        "connection",
        "add",
        "save",
        "no",
        "type",
        "wifi",
        "ifname",
        ap.device,
        "connection.uuid",
        id,
        "con-name",
        &name,
        "autoconnect",
        "no",
        "ssid",
        &ap.ssid,
    ];
    if ap.mac.is_empty() {
        add.extend(["wifi.hidden", "yes"]);
    }
    if let Some(key) = key {
        add.extend(["wifi-sec.key-mgmt", key]);
        if !save && !password.is_empty() {
            add.extend(["wifi-sec.psk-flags", "2"]);
        }
    }
    run(&add, None)?;
    let mut args = up(id).to_vec();
    if ap.mac.is_empty() {
        args.truncate(4);
    }
    let credential = (!password.is_empty()).then_some(password);
    if credential.is_some() {
        args.extend(["passwd-file", "/dev/stdin"])
    }
    if let Err(e) = run(&args, credential) {
        let _ = run(&["connection", "delete", "uuid", id], None);
        return Err(e);
    }
    // Promote only after successful association. Never modify an existing profile.
    if save {
        run(
            &[
                "connection",
                "modify",
                "uuid",
                id,
                "connection.autoconnect",
                "yes",
            ],
            None,
        )?;
    }
    Ok(())
}

fn ipv4_config(input: &str) -> io::Result<(&str, &str, &str)> {
    let bad = || io::Error::from(io::ErrorKind::InvalidInput);
    let mut args = input.split('|');
    let ip = args.next().ok_or_else(bad)?;
    let gateway = args.next().ok_or_else(bad)?;
    let dns = args.next().ok_or_else(bad)?;
    let (addr, prefix) = ip.split_once('/').ok_or_else(bad)?;
    let valid = |s: &str| {
        s.parse::<Ipv4Addr>().is_ok_and(|v| {
            !v.is_unspecified() && !v.is_multicast() && !v.is_loopback() && !v.is_broadcast()
        })
    };
    if args.next().is_some()
        || !valid(addr)
        || !matches!(prefix.parse::<u8>(), Ok(1..=32))
        || (!gateway.is_empty() && !valid(gateway))
        || (!dns.is_empty() && !valid(dns))
    {
        return Err(bad());
    }
    Ok((ip, gateway, dns))
}
pub fn advanced(op: u8, arg: &str) -> io::Result<String> {
    let invalid = || io::Error::from(io::ErrorKind::InvalidInput);
    if op == 66 {
        let n = arg
            .get(1..3)
            .and_then(|s| s.parse::<usize>().ok())
            .filter(|n| (1..=32).contains(n))
            .ok_or_else(invalid)?;
        let ssid = arg.get(3..3 + n).ok_or_else(invalid)?;
        let ap = Ap {
            mac: "",
            device: "*",
            ssid: ssid.into(),
            freq: 0,
            signal: 0,
            active: false,
            security: "WPA2",
        };
        activate(&ap, None, &arg[3 + n..], arg.starts_with('1'), nm)?;
    } else if op != 65 {
        let (id, values) = arg.split_once('|').unwrap_or((arg, ""));
        if !uuid(id) || !parse_profiles(&profiles()?).iter().any(|p| p.id == id) {
            return Err(invalid());
        }
        match op {
            67 if values.is_empty() => {
                nm(&["connection", "delete", "uuid", id], None)?;
            }
            68 | 69 => {
                let (ip, gw, dns) = if op == 69 {
                    ipv4_config(values)?
                } else {
                    ("", "", "")
                };
                nm(
                    &[
                        "connection",
                        "modify",
                        "uuid",
                        id,
                        "ipv4.method",
                        if op == 68 { "auto" } else { "manual" },
                        "ipv4.addresses",
                        ip,
                        "ipv4.gateway",
                        gw,
                        "ipv4.dns",
                        dns,
                        "ipv4.ignore-auto-dns",
                        if dns.is_empty() { "no" } else { "yes" },
                    ],
                    None,
                )?;
            }
            _ => return Err(invalid()),
        }
    }
    Ok(parse_profiles(&profiles()?)
        .iter()
        .filter(|p| !p.ssid.chars().any(char::is_control))
        .take(64)
        .map(|p| format!("{}\t{}\t{}", p.id, p.ssid, p.band))
        .collect::<Vec<_>>()
        .join("\n"))
}
pub fn networking(enabled: bool) -> io::Result<String> {
    nm(&["networking", if enabled { "on" } else { "off" }], None)?;
    Ok(String::new())
}
pub fn address() -> io::Result<String> {
    ipv4(&nm(
        &[
            "-f",
            "GENERAL.TYPE,GENERAL.STATE,IP4.ADDRESS",
            "device",
            "show",
        ],
        None,
    )?)
}
fn ipv4(data: &str) -> io::Result<String> {
    data.split("\n\n")
        .filter(|block| {
            block.lines().any(|l| l == "GENERAL.TYPE:wifi")
                && block.lines().any(|l| l.starts_with("GENERAL.STATE:100 "))
        })
        .flat_map(str::lines)
        .filter_map(|l| {
            l.strip_prefix("IP4.ADDRESS[")?
                .split_once("]:")?
                .1
                .split_once('/')?
                .0
                .parse::<Ipv4Addr>()
                .ok()
        })
        .find(|ip| {
            !ip.is_loopback() && !ip.is_unspecified() && !ip.is_multicast() && !ip.is_broadcast()
        })
        .map(|ip| ip.to_string())
        .ok_or(io::ErrorKind::NotConnected.into())
}
#[cfg(test)]
mod tests {
    use super::*;
    const MAC: &str = "02:11:22:33:44:55";
    const ROW: &str = "436166653a5cc3bc:5180 MHz:90:WPA2 WPA3:yes:wlan0:02:11:22:33:44:55";
    const ID: &str = "00112233-4455-4677-8899-aabbccddeeff";

    #[test]
    fn validated_wifi_config() {
        assert!(ipv4_config("192.168.0.10/24|192.168.0.1|1.1.1.1").is_ok());
        for v in [
            "127.0.0.1/24||",
            "192.168.1.5/0||",
            "1.2.3.4/24||-x",
            "1.2.3.4/24|||",
        ] {
            assert!(ipv4_config(v).is_err());
        }
        assert!(advanced(66, "101üpassword").is_err());
    }
    #[test]
    fn scan_limit_and_multiple_profiles() {
        let stored = format!("connection.uuid:{ID}\n802-11-wireless.ssid:other\n802-11-wireless.bssid:\n802-11-wireless.band:\n\nconnection.uuid:bb112233-4455-4677-8899-aabbccddeeff\n802-11-wireless.ssid:Cafe:\\ü\n802-11-wireless.bssid:{MAC}\n802-11-wireless.band:\n802-11-wireless-security.key-mgmt:sae\n");
        let rows = scan_rows(
            &format!("broken\n{}", format!("{ROW}\n").repeat(70)),
            &stored,
        );
        assert_eq!(rows.lines().count(), 64);
        assert!(rows
            .lines()
            .all(|line| line.split('\t').count() == 7 && line.ends_with("\t1\t1")));
        assert_eq!(parse_profiles(&stored).len(), 2);
    }

    #[test]
    fn exact_ssid_and_profile_security() {
        let mut ap = Ap::parse(ROW).unwrap();
        let data = format!("connection.uuid:{ID}\n802-11-wireless.ssid:Cafe:\\ü\n802-11-wireless.bssid:\n802-11-wireless.band:a\n802-11-wireless-security.key-mgmt:wpa-psk\n");
        let profiles = parse_profiles(&data);
        assert_eq!(ap.saved(&profiles), Some(ID));
        assert_eq!(
            ap.row(true),
            "02:11:22:33:44:55\tCafe:\\ü\t5180\t90\tWPA2 WPA3\t1\t1\n"
        );
        ap.security = "OPEN";
        assert!(ap.saved(&profiles).is_none());
        ap.security = "WPA2";
        ap.freq = 2437;
        assert!(ap.saved(&profiles).is_none());
    }

    #[test]
    fn reject_injection_invalid_and_hidden() {
        for bad in [
            "",
            "410942",
            "410a42",
            "fe",
            "e280ae",
            "XY",
            "AA1",
            "41".repeat(33).as_str(),
        ] {
            assert!(Ap::parse(&ROW.replace("436166653a5cc3bc", bad)).is_none());
        }
        for bad in [
            ROW.replace("90:", "101:"),
            ROW.replace(MAC, "--help"),
            ROW.replace("wlan0", "/bin/sh"),
        ] {
            assert!(Ap::parse(&bad).is_none());
        }
        assert!(connect("--help", "", false).is_err());
    }

    #[test]
    fn only_connected_wifi_ipv4() {
        let data = "GENERAL.TYPE:ethernet\nGENERAL.STATE:100 (connected)\nIP4.ADDRESS[1]:192.0.2.2/24\n\nGENERAL.TYPE:wifi\nGENERAL.STATE:100 (connected)\nIP4.ADDRESS[1]:192.0.2.5/24\n";
        assert_eq!(ipv4(data).unwrap(), "192.0.2.5");
        assert!(ipv4(&data.replace("100 ", "30 ")).is_err());
    }

    #[test]
    fn escaped_password_preserves_spaces_slashes_and_colons() {
        let mut bytes = Vec::new();
        write_psk(&mut bytes, " test:\\nğ ").unwrap();
        assert_eq!(
            bytes,
            "802-11-wireless-security.psk:\\040test:\\\\nğ\\040\n".as_bytes()
        );
    }

    #[test]
    fn open_and_wpa2() {
        for (security, password) in [("", ""), ("WPA2", "synthetic key")] {
            let line = ROW.replace("WPA2 WPA3", security);
            let ap = Ap::parse(&line).unwrap();
            activate(&ap, None, password, false, |args, key| {
                if args[1] == "add" {
                    assert_eq!(args.contains(&"wpa-psk"), security == "WPA2");
                    assert_eq!(args.contains(&"wifi-sec.key-mgmt"), security == "WPA2");
                } else {
                    assert_eq!(args[1], "up");
                    assert_eq!(key.is_none(), security.is_empty());
                }
                Ok(String::new())
            })
            .unwrap();
        }
    }

    #[test]
    fn secret_via_stdin_and_commit_only_on_success() {
        for save in [true, false] {
            for fail in [true, false] {
                let ap = Ap::parse(ROW).unwrap();
                let password = "synthetic:psk";
                let mut calls = Vec::new();
                let result = activate(&ap, None, password, save, |args, input| {
                    assert!(!args.join(" ").contains(password));
                    calls.push(args[1].to_string());
                    match args[1] {
                        "add" => {
                            assert!(args.windows(2).any(|a| a == ["save", "no"]));
                            assert!(args.contains(&"sae"));
                            assert_eq!(args.contains(&"wifi-sec.psk-flags"), !save);
                        }
                        "up" => {
                            assert!(args.contains(&MAC));
                            assert!(args.contains(&"/dev/stdin"));
                            assert_eq!(input, Some(password));
                            if fail {
                                return Err(io::ErrorKind::Other.into());
                            }
                        }
                        "modify" => assert!(save && !fail),
                        "delete" => assert!(fail),
                        _ => panic!(),
                    }
                    Ok(String::new())
                });
                assert_eq!(result.is_err(), fail);
                assert_eq!(
                    calls,
                    if fail {
                        vec!["add", "up", "delete"]
                    } else if save {
                        vec!["add", "up", "modify"]
                    } else {
                        vec!["add", "up"]
                    }
                );
            }
        }
    }

    #[test]
    fn existing_profile_and_refused_credentials() {
        let ap = Ap::parse(ROW).unwrap();
        activate(&ap, Some(ID), "", false, |args, input| {
            assert_eq!(
                args,
                ["connection", "up", "uuid", ID, "ifname", "wlan0", "ap", MAC]
            );
            assert!(input.is_none());
            Ok(String::new())
        })
        .unwrap();
        for password in ["", "bad\nline1234", "bad\rline1234", "bad\0line1234"] {
            assert!(activate(&ap, None, password, true, |_, _| panic!()).is_err());
        }
        for security in ["WEP", "WPA2 802.1X", ""] {
            let line = ROW.replace("WPA2 WPA3", security);
            let ap = Ap::parse(&line).unwrap();
            assert!(activate(&ap, None, "synthetic", true, |_, _| panic!()).is_err());
        }
    }
}

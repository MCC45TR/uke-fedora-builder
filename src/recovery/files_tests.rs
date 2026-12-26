// SPDX-License-Identifier: MIT
#[test]
fn bounded_gzip_rejects_trailing_truncated_or_excess_output() {
    let bytes = vec![0; 60000];
    let mut archive = gzip(&bytes, 1024, true).unwrap();
    assert_eq!(gzip(&archive, bytes.len(), false).unwrap(), bytes);
    assert!(gzip(&archive, bytes.len() - 1, false).is_err());
    assert!(gzip(&archive[..archive.len() - 1], bytes.len(), false).is_err());
    archive.push(0);
    assert!(gzip(&archive, bytes.len(), false).is_err());
}
fn unpack_hex(data: &str) -> Vec<u8> {
    data.split_ascii_whitespace()
        .map(|b| u8::from_str_radix(b, 16).unwrap())
        .collect()
}

#[test]
fn preview_is_bounded_and_checks_selection() {
    let fixture = Fixture::new("preview");
    let mut m = fixture.manager();
    let dir = fixture.0.join("home");
    let png = unpack_hex(
        "
        89 50 4e 47 0d 0a 1a 0a 00 00 00 0d 49 48 44 52
        00 00 00 01 00 00 00 01 08 04 00 00 00 b5 1c 0c
        02 00 00 00 0b 49 44 41 54 78 da 63 64 f8 0f 00
        01 05 01 01 27 18 e3 66 00 00 00 00 49 45 4e 44
        ae 42 60 82",
    );
    fs::write(dir.join("pixel"), png).unwrap();
    fs::write(dir.join("text"), "İçerik\r\nİkinci\tSatır").unwrap();
    fs::write(dir.join("binary"), vec![0xff; 20000]).unwrap();
    fs::write(dir.join("long"), "İ".repeat(25000)).unwrap();
    symlink("text", dir.join("alias")).unwrap();
    assert!(m.execute(16, "home/text", "").is_err());
    m.execute(0, "home", "").unwrap();
    assert_eq!(
        m.execute(16, "home/text", "").unwrap(),
        "İçerik\nİkinci\tSatır"
    );
    assert_eq!(
        m.execute(16, "home/pixel", "").unwrap(),
        "RGB\t1\t1\n000000"
    );
    let hex = m.execute(16, "home/binary", "").unwrap();
    assert!(hex.starts_with("00000000  ff ff") && hex.len() < 24000 && hex.ends_with('…'));
    let long = m.execute(16, "home/long", "").unwrap();
    assert!(long.ends_with('…') && long.len() < 25000);
    assert!(m.execute(16, "home/alias", "").is_err());
    fs::write(dir.join("text"), "changed").unwrap();
    assert!(m.execute(16, "home/text", "").is_err());
}

#[test]
fn image_descriptor_is_selected_read_only_and_pinned() {
    let fixture = Fixture::new("descriptor");
    let home = File::open(fixture.0.join("home")).unwrap();
    let (a, mut b) = UnixStream::pair().unwrap();
    let thread = std::thread::spawn(move || {
        let mut m = Manager::new(home, None, 0);
        m.execute(0, "home/Documents", "").unwrap();
        for _ in 0..3 {
            let mut op = [0];
            b.read_exact(&mut op).unwrap();
            assert_eq!(op, [source::OPEN]);
            let src = packet(&mut b).unwrap();
            assert!(packet(&mut b).unwrap().is_empty());
            source::serve(&mut b, &m, &src).unwrap();
        }
    });
    let mut backend = Backend {
        authorized: Some(crate::fedora::Link(a)),
        ..Backend::default()
    };
    let src = "home/Documents/a";
    assert!(image_source(&mut backend, src).is_err());
    backend.touched = true;
    assert!(image_source(&mut backend, "home/Documents/../a").is_err());
    let mut fd = image_source(&mut backend, src).unwrap();
    assert!(fd.write_all(b"x").is_err());
    fs::rename(fixture.0.join(src), fixture.0.join("home/b")).unwrap();
    fs::write(fixture.0.join(src), "changed").unwrap();
    let mut contents = String::new();
    fd.read_to_string(&mut contents).unwrap();
    assert_eq!(contents, "fixture");
    assert!(image_source(&mut backend, src).is_err());
    thread.join().unwrap();
}

#[test]
fn authenticated_file_roundtrip_and_rejections() {
    let fixture = Fixture::new("crypto");
    let mut m = fixture.manager();
    let src = "home/Documents/a";
    let encrypted = "usb/test.ukeenc";
    let bytes: Vec<u8> = (0..600001).map(|i| (i * 137) as u8).collect();
    fs::write(fixture.0.join(src), &bytes).unwrap();
    m.execute(0, "home/Documents", "").unwrap();
    assert!(m.execute(17, src, "usb/no\nshort").is_err());
    assert!(m.execute(17, src, "usb/../bad\n0123456789").is_err());
    let target = "usb/test.ukeenc\n0123456789";
    m.execute(17, src, target).unwrap();
    finish(&mut m).unwrap();
    assert!(m.execute(17, src, target).is_err());
    let mut cipher = fs::read(fixture.0.join(encrypted)).unwrap();
    assert_eq!(&cipher[..8], b"UKEENC01");
    assert_eq!(cipher.len(), bytes.len() + 52);
    assert_ne!(&cipher[36..36 + 512], &bytes[..512]);
    m.execute(0, "usb", "").unwrap();
    let restored = "home/restored\n0123456789";
    m.execute(18, encrypted, "home/restored\nwrong-phrase")
        .unwrap();
    assert_eq!(finish(&mut m).unwrap_err().raw_os_error(), Some(74));
    assert!(!fixture.0.join("home/restored").exists());
    m.execute(18, encrypted, restored).unwrap();
    finish(&mut m).unwrap();
    assert_eq!(fs::read(fixture.0.join("home/restored")).unwrap(), bytes);
    assert!(m.execute(18, encrypted, restored).is_err());
    cipher[501234] ^= 1;
    fs::write(fixture.0.join(encrypted), &cipher).unwrap();
    m.execute(0, "usb", "").unwrap();
    m.execute(18, encrypted, "home/damaged\n0123456789")
        .unwrap();
    assert_eq!(finish(&mut m).unwrap_err().raw_os_error(), Some(74));
    assert!(!fixture.0.join("home/damaged").exists());
    assert_eq!(fs::read(fixture.0.join(src)).unwrap(), bytes);
}

#[test]
fn zip_tree_roundtrip_including_empty_and_multiblock_data() {
    let fixture = Fixture::new("zip");
    let mut m = fixture.manager();
    let dir = fixture.0.join("home/Documents");
    fs::create_dir(dir.join("Boş")).unwrap();
    fs::write(dir.join("empty"), []).unwrap();
    let mut bytes = vec![0; 345679];
    crypto::random(&mut bytes).unwrap();
    fs::write(dir.join("data"), &bytes).unwrap();
    m.execute(0, "home", "").unwrap();
    let zip = "usb/docs.zip";
    assert!(m
        .execute(21, "home/Documents", "home/Documents/self.zip")
        .is_err());
    m.execute(21, "home/Documents", zip).unwrap();
    finish(&mut m).unwrap();
    assert!(m.execute(21, "home/Documents", zip).is_err());
    m.execute(0, "usb", "").unwrap();
    m.execute(19, zip, "").unwrap();
    let listing = finish(&mut m).unwrap();
    assert!(listing.starts_with("done\t0\t0\n") && listing.contains("Documents/data\t345679"));
    m.execute(20, zip, "home/unpacked").unwrap();
    finish(&mut m).unwrap();
    assert!(m.execute(20, zip, "home/unpacked").is_err());
    let result = fixture.0.join("home/unpacked/Documents");
    assert_eq!(fs::read(result.join("data")).unwrap(), bytes);
    assert!(result.join("Boş").is_dir());
    assert_eq!(result.join("empty").metadata().unwrap().len(), 0);
    symlink("/etc", dir.join("bad")).unwrap();
    m.execute(0, "home", "").unwrap();
    m.execute(21, "home/Documents", "usb/no.zip").unwrap();
    assert!(finish(&mut m).is_err());
    assert!(!fixture.0.join("usb/no.zip").exists());
}

#[test]
fn standard_stored_zip_rejects_traversal_symlink_corruption_and_size_mismatch() {
    let fixture = Fixture::new("foreign");
    let mut m = fixture.manager();
    let path = "home/plain.zip";
    // Info-ZIP zip -X -0 plain.zip plain, file "plain" contains "hello".
    let source = unpack_hex(
        "
        50 4b 03 04 0a 00 00 00 00 00 15 00 9b 5d 86 a6
        10 36 05 00 00 00 05 00 00 00 05 00 00 00 70 6c
        61 69 6e 68 65 6c 6c 6f 50 4b 01 02 1e 03 0a 00
        00 00 00 00 15 00 9b 5d 86 a6 10 36 05 00 00 00
        05 00 00 00 05 00 00 00 00 00 00 00 00 00 00 00
        a4 81 00 00 00 00 70 6c 61 69 6e 50 4b 05 06 00
        00 00 00 01 00 01 00 33 00 00 00 28 00 00 00 00
        00",
    );
    for i in 0..7 {
        let mut bytes = source.clone();
        match i {
            0 => {
                bytes[30..35].copy_from_slice(b"../xx");
                bytes[86..91].copy_from_slice(b"../xx");
            }
            1 => bytes[81] = 0xa1,
            2 => bytes[35] ^= 1,
            3 => bytes[64] = 6,
            4 => bytes[86] ^= 1,
            5 => bytes.truncate(100),
            _ => (),
        }
        fs::write(fixture.0.join(path), bytes).unwrap();
        m.execute(0, "home", "").unwrap();
        m.execute(20, path, "usb/new").unwrap();
        if i < 6 {
            assert!(finish(&mut m).is_err());
            assert_eq!(fs::read_dir(fixture.0.join("usb")).unwrap().count(), 0);
        } else {
            finish(&mut m).unwrap();
            assert_eq!(fs::read(fixture.0.join("usb/new/plain")).unwrap(), b"hello");
        }
    }
}

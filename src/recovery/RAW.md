# Encrypted partition images

Connect a USB drive with one ext4 partition before opening **Backup → Encrypted
USB backup → Raw partition**. Sign in with an installed Fedora administrator
account. The operation closes the Recovery SSH session.

1. Select one partition. Confirm on the built-in touchscreen and enter a
   passphrase of at least 12 characters. Keep the passphrase separately.
2. Leave power and USB connected through readback. The result shows the
   filename and the SHA-256 digest of the original image.
3. Choose **Backups** to inspect the encrypted images on this drive. Select
   an image and choose **Verify image**. The list alone does not verify
   content.
4. To recover the original bytes, choose **Export as a file on USB** and
   confirm locally. The new `.img` file is **unencrypted**. Keep the drive
   private. Recovery refuses to replace any existing file.

| Eligible source | Size per slot |
| --- | ---: |
| `boot_a`, `boot_b` | 96 MiB |
| `vendor_boot_a`, `vendor_boot_b` | 96 MiB |
| `dtbo_a`, `dtbo_b` | 24 MiB |
| `vbmeta_a`, `vbmeta_b` | 128 KiB |

Each image covers the entire selected partition, including padding. The
reader checks the Uke hardware identity, UFS controller, unique partition
label, stock partition number, geometry, image header and activity. A layout
mismatch, active mount, holder, overlapping extent or failed exclusive claim
blocks the read. Private partitions, calibration, user data, other firmware
and whole disks are outside this interface. There is no partition write,
slot change or automatic installation.

Allow space for each output plus 2 GiB and 1,024 spare inodes. Recovery
requires healthy battery status, at least 40% charge and the normal Fedora
storage reserve. USB listings support up to 256 images and 32,768 root
directory entries. Exit the session before disconnecting the drive.

## Portable file format

Preserve the exact name `<partition>-<lowercase UUID>.ukeraw`. The file
starts with the eight ASCII bytes `UKERAW01`, 16 bytes of random salt and
a 12-byte random IV. Scrypt uses the UTF-8 passphrase, N = 131072, r = 8,
p = 1 and a 32-byte output. AES-256-GCM authenticates the 36-byte header
followed by the basename without `.ukeraw` as additional data. Ciphertext
covers exactly the partition size. A 16-byte authentication tag ends the
file. Renaming the image to a different slot or generation causes verification
to fail.

Recovery syncs and decrypts the encrypted output before publication and
compares its digest with the source stream. Export verifies the full input
before creating an anonymous file, authenticates it again during extraction
and compares the exported file's digest after syncing. Verification checks
backup integrity only. It does not establish OEM authenticity or bootability.

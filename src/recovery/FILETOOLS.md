# Local file tools

Open Files after local administrator authentication. Select an item in
Home or on mounted USB storage. Operations use the signed-in user's
permissions. Refresh the directory after a file changes. Links, device
nodes and paths crossing other mounts are excluded. New outputs require
write mode, a new name and space for the output plus a 1 GiB reserve.
The original remains in place.

## Preview

The viewer shows up to 24 KiB of UTF-8 text or a hex view of the first
4 KiB of other files. PNG previews fit within 192 × 192 pixels. The decoder
accepts up to 12 MiB of input and 8,388,608 pixels, with at most 16,384 pixels
on either side. Unsupported or damaged images use the hex view.

## Encrypt and decrypt

Choose a long, unique passphrase and retain it separately. Losing it
prevents recovery. The input and output are separate files. Encrypting a
file leaves its plaintext original on disk. A directory can be compressed
first, then the ZIP can be encrypted. The ZIP itself remains unencrypted.

The `.ukeenc` format supports files up to 32 GiB. It uses OpenSSL scrypt
(N = 131072, r = 8, p = 1, 32-byte key) with the exact UTF-8 passphrase
and a fresh 16-byte salt. The 36-byte header contains ASCII `UKEENC01`,
the salt and a fresh 12-byte nonce, in that order. AES-256-GCM authenticates
the header as additional data. The ciphertext follows the header, followed
by the 16-byte authentication tag. The filename is external to the format.
Decryption verifies the entire stream before staging output and checks it
again during writing. A wrong password or damaged file leaves the final
name unused. Recovery never passes the password to a shell or subprocess.

## ZIP files

Compress a file or directory, list the entries in a ZIP or extract it to a
new directory. A listing shows names and declared sizes. Extraction checks
the actual sizes and CRCs. ZIP checksums detect accidental corruption and
provide no proof of authorship.

Supported archives are single-volume ZIP32 with UTF-8 or ASCII paths,
stored or DEFLATE data and up to 8,192 entries. Archives must be smaller
than 4 GiB, with at most 4 MiB of central directory data and 32 GiB when
expanded. Limits on directory depth and memory also apply. Recovery refuses
encrypted ZIPs, links, absolute paths, parent traversal and duplicate names.
Extracted files use private permissions. Archive ownership and executable
bits are discarded.

On filesystems without unnamed temporary files, Recovery stages new files
under random hidden names ending in `.partial`. Extraction also uses a
private staging directory. An interruption can leave partial data there.
Keep external media connected until the operation finishes. Do not use
a partial file as an installation image.

## Browsing and selecting a destination

Tap a folder to enter it. Tap a regular file for a preview. Use the three
view controls for a list with sizes and modification times in UTC, an icon
grid, or adjacent columns with nearby folders and a preview. Use Search
within the current directory. The order control cycles through name, size
and modification time. Tap Hidden to include dot files. Use the arrows or
swipe vertically across an item to change pages.

Hold for about half a second, use the row menu or right-click. Tap outside
the floating menu to dismiss it. Choose More actions to create an archive,
inspect or extract a ZIP, encrypt a regular file, decrypt a .ukeenc file,
or review an installation or raw image. A password is 8–128 UTF-8 bytes.
The decrypted output ends in .decrypted. Keep the original until you verify
the result. Locking the tablet ends access to the file list.

Tap USB to mount supported removable storage. Unmount it from the lower
toolbar before disconnecting. For local IMG actions, close the network and
serial services, unmount USB and select a trusted regular file under Home.
Read-only mounting supports raw ext4 and SquashFS images. The loop device
uses read-only and automatic cleanup flags. The mount disallows devices,
executables and set-ID programs. ext4 journal replay stays off. Use the
Image location to return to the mount and Unmount to release it.

## Installation and raw partition images

The ZIP install action stages a supported archive in private RAM and opens
the existing installer verification flow. A supported Xiaomi firmware ZIP
can be verified. A matching Fedora installation requires separate local
erase confirmation and will erase user data. Other ZIPs can be inspected as
archives. Recovery never runs an updater script from the selected ZIP.

Writing an IMG destroys data on the selected destination. Keep a separate
backup. Use only a trusted raw filesystem image for the chosen target.
The picker lists eligible Linux data partitions on idle removable USB GPT
disks. It excludes internal storage, mounted disks and protected GPT entries.
Boot, Android sparse, and whole-disk images are unsupported. The image size
must be a multiple of the logical sector size and fit the selected extent.
Check the device, partition number, size and sector range on the tablet.
The confirmation requires typing WRITE and a local touchscreen action
between 2 and 45 seconds after review. The write cannot be cancelled.

Recovery rechecks the pinned file, device identity, both GPT copies, activity,
kernel map and battery before writing. The worker streams the image, syncs,
compares the destination SHA-256 with the written data and checks both GPT
copies again. Any unused tail remains unchanged. This operation has no undo.
If verification fails, stop using the target until independently checked.

## Working in two panes

Choose the split view and tap a pane to activate it. Tap the address bar
to navigate within the authenticated roots. Select multiple entries or
drag an item to the other pane to prepare a copy. The queue accepts up to
128 entries and supports progress, pause, resume and cancellation. A
paused transfer is cancelled on lock. Closing the session discards the
queue. Review the destination after any interrupted transfer.

Use the folder tools for disk usage and duplicate searches. Duplicate
candidates are nonempty files, with a limit of 50,000 entries and 32 GiB
of candidate content. Review results before removing files. Properties
can compute a SHA-256 hash. The signed runtime includes JPEG and WebP
codecs for the user worker. SVG source, selected PDF text, WAV samples and
media headers are inspected without active scripts or a playback engine.

## Encrypted USB backup sets

Select Home, /etc, /usr with /opt, and /var/lib individually. Each selection
has its own incremental history. Check free space, create a full backup
before an incremental one, and verify the chain on the original USB medium.
Browse and compare regular home files in individual generations. To restore
a file choose a new name under an existing folder in home and confirm
locally. SSH backups use the full selection. Keep a separate backup of
important data. A scoped archive does not include raw boot partitions.

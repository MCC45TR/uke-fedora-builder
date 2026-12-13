# Standalone Fedora rescue input

Run the **Standalone Fedora rescue** workflow on a native AArch64 runner.
Supply the exact signed unstable kernel RPM version-release, the matching
kernel source commit, the measured Super capacity and the planned rescue
capacity. The workflow checks the kernel cohort before composing the
read-only Fedora root and verifying its dm-verity container.

The `unqualified-fedora-standalone-rescue-verity` artifact contains
`verity/rescue.verity`, `verity/geometry-and-root.json`,
`rescue-composition.json` and their receipts. Run `sha256sum -c SHA256SUMS`
in the extracted artifact before passing the inputs to the offline carrier
producer.

## Assemble the carrier

Use original Fedora android-tools, e2fsprogs, dosfstools, util-linux and
veritysetup on the host. Provide complete ESP and Fedora boot images
with approved SHA-256 digests, an unused swap UUID and a new output
directory under a parent owned by the caller.

```sh
bash src/image/build-fedora-rescue-carrier.sh \
    SUPER_BYTES ESP_RAW ESP_SHA256 BOOT_RAW BOOT_SHA256 RESCUE_VERITY \
    VERITY_REPORT VERITY_SHA256 FRESH_SWAP_UUID NEW_CARRIER
```

The producer preserves the ESP bytes and audits the Fedora boot
filesystem before and after resizing its copy. It initializes empty
swap, places the verity container in the read-only tail, and reads back
the four payload ranges and all six LP metadata copies. The output
contains `super.raw`, carrier receipts and a checksum manifest.

## Prepare the enrollment

Use the native layout reader and signed kernel input receipt from their
producers. Pin their digests, the verity report and the composition.

```sh
bash src/image/prepare-fedora-rescue-signing-input.sh \
    LAYOUT_READER READER_SHA256 CARRIER_RAW RESCUE_VERITY \
    VERITY_REPORT VERITY_SHA256 RESCUE_COMPOSITION COMPOSITION_SHA256 \
    KERNEL_INPUTS KERNEL_SHA256 COHORT_ID NEW_REQUEST SIGNER_SPKI_SHA256
```

The signer uses the exact `manifest.bytes` and its registered key.
Supply the approved `signing-request.json` and its independently pinned
digest to the native ARM64 entry producer. Its signer pin must match the
independently approved SPKI pin. The producer verifies the detached
signature and reads the approved metadata and rescue extent back.

```sh
bash src/image/build-fedora-rescue-entry.sh \
    CARRIER_RAW RESCUE_BYTES SIGNED_INPUT COHORT_ID RELEASE KERNEL_SOURCE \
    SIGNER_SPKI_SHA256 APPROVED_REQUEST REQUEST_SHA256 NEW_ENTRY_TREE
```

Retain the detached signature and verification receipts with the carrier.
Fitted deployment requires an accepted recovery path and separate entry,
console and return qualification.

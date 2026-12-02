# Kernel and Fedora image construction

The kernel repository owns the standalone `senemos.sh` entry and its pinned
host environment. See its [build guide](https://github.com/MCC45TR/senemos-uke-kernel-mainline/blob/main/docs/BUILDING.md).

```sh
git clone https://github.com/MCC45TR/senemos-uke-kernel-mainline.git
cd senemos-uke-kernel-mainline
./senemos.sh --build 7.2.9 --distro=fedora --test
```

In the multi-repository Uke workspace, invoke
`./senemos-uke-kernel/senemos.sh`. The old root kernel entry is removed.
Verified archives and reusable build/artifact output belong to the kernel
checkout. Firmware, image inputs, boot handoff and target-image construction
remain independent from kernel package acceptance.

The workspace image entry is `ukelinux.sh`. It uses the Fedora builder
to produce local Core candidates; future accepted releases belong to `uke-linux-images`.
Current image prerequisites and failed/corrected trials are in the
[private engineering records](https://github.com/MCC45TR/uke-linux-docs).
Local filesystem acceptance is recorded separately from untested tablet boot.

Boot ABI receipts extract the core rows from the final Kbuild `Module.symvers`.
Both boot stages rebuild modules before comparing those rows. A legacy
`vmlinux.symvers` file can survive cache reuse and must not establish current
exports. `tests/kernel-export-contract.sh` covers stale receipts, changed core
symbols/CRCs and missing tables while allowing module-only export changes.

See [Core image construction](IMAGES.md) for the locked runtime closure,
ESP32 debug profile, local filesystem checks and unresolved device release gates.

## Standalone Fedora rescue entry

Prepare the literal enrollment bytes from the sealed carrier and the
verified Linux-profile rescue composition. Run the native
`UKE_FEDORA_RESCUE_LAYOUT_CLI` reader built from
`src/image/axion-rescue-layout.cpp` in the native producing job.
Use the reader, verity report, composition and signed kernel input
digests from their producer receipts.

Dispatch the native source-contract workflow with `build_rescue_verity`,
`rescue_installed_root_profile=linux`, the measured `verity_super_bytes`
and the chosen `standalone_rescue_bytes`. Pin both the signed kernel EVR
and its source. The `unqualified-fedora-standalone-rescue-verity` artifact
contains `verity/rescue.verity`, `verity/geometry-and-root.json`,
`rescue-composition.json` and their producer receipts. The qualification
report records the planned tail extent. The native reader verifies the
actual carrier extent during signing preparation.

Assemble a fresh offline carrier from full, digest-pinned ESP and Fedora
boot images and the retained verity container. Use Fedora android-tools,
e2fsprogs, dosfstools, util-linux and veritysetup on the host. Pass an
existing output parent owned by the caller and an unused swap UUID.

```sh
bash src/image/build-fedora-rescue-carrier.sh \
    SUPER_BYTES ESP_RAW ESP_SHA256 BOOT_RAW BOOT_SHA256 RESCUE_VERITY \
    VERITY_REPORT VERITY_SHA256 FRESH_SWAP_UUID NEW_CARRIER
```

The output contains `super.raw`, LP and filesystem receipts, and SHA-256
checksums. The producer preserves ESP bytes, checks the boot filesystem
before and after resizing its copy, initializes empty `linux_swap`, and
reads back all four logical payloads and all six LP metadata copies.
This step creates an offline artifact. Existing swap migration, enrollment
signing and device installation are separate operations. Use the sealed
`super.raw` as `CARRIER_RAW` below.

```sh
g++ -std=c++20 -Wall -Wextra -Werror -DUKE_FEDORA_RESCUE_LAYOUT_CLI \
    src/image/axion-rescue-layout.cpp -o read-fedora-rescue-layout
```

```sh
bash src/image/prepare-fedora-rescue-signing-input.sh \
    LAYOUT_READER READER_SHA256 CARRIER_RAW RESCUE_VERITY \
    VERITY_REPORT VERITY_SHA256 RESCUE_COMPOSITION COMPOSITION_SHA256 \
    KERNEL_INPUTS KERNEL_SHA256 COHORT_ID NEW_REQUEST [SIGNER_SPKI_SHA256]
```

The request contains `manifest.bytes`, the verified layout and pinned
input reports. Provide the independently registered signer SPKI digest
to bind the request to that signer. An unsigned request with no signer
pin records that field as null. The custodian signs the literal
`manifest.bytes` using RSA-4096 PSS with SHA-256, MGF1 SHA-256 and a
32-byte salt. Supply the unchanged manifest, public key and detached
signature to the entry producer.

The ARM64 rescue producer builds and enrolls a dedicated PID 1 for a Fedora
carrier. It uses the original Fedora `lpdump` to inspect every readable LP
copy and verifies the carrier's rescue data against the enrolled digest.

```sh
bash src/image/build-fedora-rescue-entry.sh \
    CARRIER_RAW RESCUE_BYTES SIGNED_INPUT COHORT_ID KERNEL_RELEASE \
    KERNEL_SOURCE_COMMIT SIGNER_SPKI_SHA256 NEW_ENTRY_TREE
```

The signed input uses `UKE-FEDORA-RESCUE-v1` and the
`fedora-standalone-rescue-v1` layout. The output tree contains the dedicated
`/init` link, native executable and immutable enrollment under
`/usr/lib/uke-fedora-rescue`. Pin the digest of its `SHA256SUMS` file when
passing the tree to kernel initramfs assembly. The dedicated rescue
initramfs supplies the matching signed kernel modules, Fedora runtime
libraries, `lpdump` and util-linux `switch_root`.

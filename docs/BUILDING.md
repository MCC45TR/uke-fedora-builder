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

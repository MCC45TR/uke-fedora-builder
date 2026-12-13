# Public source and image builds

1 November 2026: image builds use signed Fedora/COPR packages by default.
`--build-from-source` explicitly enables kernel compilation and missing stable
platform source builds. `scripts/build-image.sh` invokes the same image entry as
the root `ukelinux.sh`. Missing packages stop assembly; no automatic source
fallback is used. `--kernel-rpm` freezes an exact signed kernel cohort.

Read [current profiles and installation limits](IMAGE-PROFILES.md) before
selecting a channel, boot method or filesystem. Historical build records apply
only to their original releases.

### Rawhide verified recovery snapshot

The Fastboot workflow input `fastboot_verified_rescue` requires a signed
`uke-verified-rescue` RPM for the requested kernel EVR and ABI. The rescue worker
checks for the kernel's dm-verity module. The assembly job verifies the COPR
signature, both boot wrapper hashes and the recovery container digest before
adding the RPM to the ZIP. Fastboot only executes the existing flash task list.

The companion installs through DNF and depends on the exact kernel RPM and
dm-verity module. `sudo uke-verified-rescue open` opens the packaged snapshot
as `/dev/mapper/uke-verified-rescue` while the matching kernel is running.
The administrator can mount it read-only. After unmounting, close the mapping
with `sudo veritysetup close uke-verified-rescue`. The installed desktop uses
its existing writable filesystem.

The release producer uses
`packaging/rpm/verified-rescue/prepare.sh RESCUE_DIR SUPER_PROFILES_JSON EPOCH OUT`
to prepare source inputs for the matching COPR channel. The reserve required by
that command includes the expanded snapshot and the compression workspace.
Set the workflow input `fastboot_prepare_verified_rescue_sources` to generate
these inputs from the selected signed kernel and original Fedora recovery
packages. Once COPR publishes the matching RPM, enable
`fastboot_verified_rescue` for ZIP assembly.

## Start

Use a Linux host running Ubuntu, Fedora, openSUSE, Arch Linux or Alpine, with
x86_64 or AArch64 architecture. Install Git using the host package manager to
obtain the source. On minimal Alpine, invoke the entry with `sh`; it offers to
install Bash before opening the menu.

```sh
git clone --recurse-submodules https://github.com/MCC45TR/uke-linux.git
cd uke-linux
./ukelinux.sh
```

The menu asks for image or kernel, boot mode, filesystem, desktop, package
channel and output directory. Explicit CLI selections are retained. The default
output parent is `out` below the directory from which the command was invoked,
including when the entry is invoked by an absolute path from elsewhere.
Each invocation creates a new private run directory and preserves older output.
The output filesystem must enforce a user-owned mode-0700 directory; otherwise
the build refuses before copying any private input. A filesystem that ignores
Unix permissions is unsuitable even if it has enough free space.

```sh
./ukelinux.sh --build image --mode multiboot --filesystem ext4 \
  --desktop kde --channel stable --out ./out

./ukelinux.sh --build image --mode singleboot --filesystem f2fs \
  --desktop gnome --channel stable --out ./out

./ukelinux.sh --build kernel --channel stable --out ./out

./ukelinux.sh --build image --mode singleboot --filesystem btrfs \
  --desktop kde --channel dev --dry-run
```

Every source kernel build is cached under `out/cache/kernel-builds/` by source commit, exact Linux version and producer. The producer includes the build route, worker configuration, executable kernel build scripts and exact worker image IDs. A changed helper compilation rule or worker therefore selects a different cache entry. After `--build kernel`, an image build with `--build-from-source --reuse-kernel` checks the entry's checksums, source and producer before restoring it. The manifest retains the original producer and the current requested kernel selection. A damaged entry is replaced by the next kernel build.

`--jobs` accepts 1 through the number of online CPUs and defaults to all of them. `--linux-size` accepts 8192 through 65536 MiB and
defaults to 16384. The sparse codec has a 64 GiB raw-image bound. Allow at least
8 GiB for package/tool work plus twice the selected root size in package mode;
source mode requires 64 GiB plus three times the root size. No
generic ARM64 kernel is substituted.

x86_64 hosts run every step that executes no AArch64 code in a native worker:
the kernel is cross-compiled with LLVM, and the root is installed with native
`dnf5 --forcearch=aarch64`. QEMU user emulation, through the host binfmt handler,
runs only the initramfs base, the stable-channel hardware packages, RPM
scriptlets and three `chroot` commands. A root stage fails if any scriptlet
failed under emulation. Set `UKE_CROSS=0` to emulate every AArch64 step instead.

`--kernel VERSION|latest|lastest` selects the Linux version. The default is `kernel.default_version` in the policy. `latest` is kernel.org's newest stable release; it is resolved once per build, before any worker starts, and `lastest` is accepted as an alias. The selected source must pass its actual SRPM producer's `make validate version=VERSION` checks before source downloads. A profile accepted by another host build route does not admit this native RPM route. Unsupported versions stop explicitly without substituting a generic or older kernel. The kernel release (for example `7.2.12-20`) is read from the selected source's spec, so the initramfs, RPMs and module paths match. `manifest.json` records the requested selection, the resolved version, the source commit and the release.

The policy source is pinned to Uke Linux 7.3.0-33. `UKE_KERNEL_REPO=PATH` uses a
committed local checkout instead; an invalid or modified checkout is refused.
Offline builds require the exact pinned source, or that explicit local checkout.
Workers receive an immutable source snapshot. `latest` still needs a profile
admitted by the selected SRPM producer.

## Selections

See the [shared image profile](IMAGE-PROFILES.md). The builder pins signed
repository and kernel inputs. Each channel has its own key and cache.
An unavailable Fedora target fails before worker preparation.

## Host preparation and input verification

Missing host tools are offered through APT, DNF, Zypper, Pacman or APK. The
package list is shown before confirmation. Podman is preferred; an operational
Docker engine can also be used. Rootless Podman UID/GID preparation and
AArch64 binfmt registration require their own confirmation when needed.
`--yes` supplies consent for these preparation operations in unattended runs.
No host distribution upgrade is performed except Pacman's required synchronized
`-Syu` transaction when installing missing packages.

Containers install the compiler, RPM BuildRequires, DNF, filesystem tools and
libguestfs. Native build and filesystem workers are built from public Fedora
base digests in `configs/build-rules.json`, rather than assumed local image IDs.
The generated container IDs and exact package inventories are recorded with the
output. The base digest is pinned; packages installed from live repositories
are not a frozen toolchain snapshot.

The native kernel producer verifies the upstream archive hash, detached
OpenPGP signature, adaptation manifests and boot-source hashes. Its original
Fedora `python3` BuildRequires supports upstream Kbuild on the host only; it is
not copied into the initramfs or installed as a project tablet service.
Source-built local kernel RPMs are unsigned and identified as such. Remote RPM
signature verification stays enabled, and the selected COPR key fingerprint is
checked before import. Original Fedora desktop Python dependencies are admitted
only when their payload bytes match separately signature-verified Fedora RPMs.

`--dry-run` validates choices and prints the plan without installing anything,
creating output or running containers; it does not require `jq`. `--offline`
requires previously prepared worker images, upstream kernel inputs, repository
metadata, package caches and signing keys under the same output parent. A cold
offline run fails. Cache files still undergo the same verification. The script
never substitutes an unsigned download for a missing signed package.

## Device-local inputs

Generic composition requires no private touch reference, unit identifier,
backup image or calibration archive. Generic OEM firmware is installed from
the public signed firmware package. Its notices and redistribution review remain
separate from source availability; an image containing it is not automatically
a public release artifact.

Touch startup is conditional on that device's own reference. An optional
`--touch-reference FILE` accepts a regular, non-symlink file of exactly 5432
bytes and mode 0600. It is copied only into the local root, and the output
manifest records that private data are included. These checks establish shape
and permissions, not calibration quality or panel compatibility. Use only an
already qualified local CSOT capture. Do not copy another device's reference.
The public probe source is in `uke-sensors/src/touch-normal-probe.cpp`; its
panel/GPIO admission and physical capture acceptance remain prerequisites.
This workflow does not assert that a new device has completed them.

Without a qualified reference, touch remains unavailable; use USB input for
first account setup. No password, human account, SSH host key or remote root
login is shipped. SSH is installed but disabled. Stock persist is mounted
read-only by the existing explicit fstab policy. Automatic kernel activation
is disabled in both update policies.

## Output and manual installation

Use the manifest, checksums and [installation guide](IMAGE-PROFILES.md).
Raw build outputs have no installation approval. Preserve all backups and
independent recovery. Keep the bootloader unlocked.

## Validation scope

The public shell fixtures cover all 648 selection plans, three kernel channels,
invalid input, package-consent refusal, missing-`jq` planning and output paths.
The source change also extends parser fixtures for the explicit Linux profile.
Native x86_64 Fedora 44, Fedora 45 and Rawhide container user-creation checks
passed for Bash, Fish and Zsh. Fedora 44 libdnf5 5.4.6 compilation and signed local
repository fixtures passed. These checks do not validate AArch64 execution, a
graphical first-account flow, image composition or tablet hardware. Those remain
required acceptance checks. Historical `core`, `boot` and `boot-pair` commands remain available for
their dated frozen contracts; their old caches are not prerequisites here.

## Manual CI source selection

The `Public image build (manual)` workflow requires `workspace_commit`, a full
40-character `MCC45TR/uke-linux` commit, and `kernel_version`, an explicit Linux
version supported by that commit's kernel component. Moving branch names and
`latest` are refused. The workspace is checked out detached and its recorded
submodule commits are initialized without following component branches. The
kernel source comes from that selected workspace through `UKE_KERNEL_REPO`.

The workflow revision controls acquisition; the selected aggregate's builder
revision performs the build. The local `source-identity.txt` receipt names both,
the requested Linux version and every initialized component commit, including
when the later build fails. Retain this receipt beside the produced manifests.
A commit without the builder's local-kernel selection contract is not an
admitted historical build recipe; inspect compatibility before dispatch.

This freezes project source selection, not the entire package universe. Stable
hardware sources retain the builder policy's explicit commit; Stable/Dev
RPM repositories and Fedora Rawhide may change. Archive the actual signed RPM
set, repository metadata, container digests and output hashes before claiming
reproducibility. This workflow neither publishes nor proves tablet acceptance.

From this repository, `bash tests/workspace-source.sh` checks selection against
moving aggregate/component branches using disposable local Git repositories;
it also refuses branch aliases, missing commits and occupied destinations.

### Cohort admission for the current recipe

Historical aggregates must declare version 1 in the selected builder's
`configs/source-selection.json`; absent, disabled or unknown capabilities are
refused before its build entry runs. Select a reviewed aggregate that pins this
builder revision. The declaration is a compatibility contract, not a signature
or evidence that arbitrary third-party code implements the contract correctly.

The existing kernel metadata now binds `kernel/payload.sha256`, a producer byte
inventory of the Image, config, modules and DT files. Before creating rootfs.tar,
the builder compares the installed fresh root against that inventory, the producer
RPM NEVRA/source-RPM records, selected boot files and extracted kernel Image.
Boot header root selection and fstab must agree with the request. The existing
manifest gains `cohort_validation`; its final filesystem flag is set only after
the existing independent readback and sparse decoder checks succeed.

`bash tests/cohort.sh` uses tiny synthetic payloads and the real boot codec to
refuse changed source/release metadata, package records, module/config/DT bytes,
extra/missing/symlink modules, boot files, embedded Image and root selection.
This checks producer/consumer consistency, not ELF vermagic semantics, physical DT
correctness, firmware compatibility, signature trust, rollback or tablet boot.
Those facts remain explicitly unverified. Old kernel caches without the new
producer inventory cannot pass root admission; rebuild the matching kernel.
## Explicit EL2/KVM profiles

25 October 2026: source preparation only; the profile changes below have not
been tested. `--kernel-profile normal` remains the default and keeps the existing
ordinary source/family policy. `--kernel-profile el2-require --channel stable`
selects the isolated Linux 7.3 KVM producer. Linux `7.3` is normalized to package
version `7.3.0`. `--kernel` selects a version; `--channel` selects the RPM
repository; neither substitutes for a kernel profile.

```bash
./ukelinux.sh --build kernel --kernel 7.3 --kernel-profile el2-require --channel stable --skip-tests
```

`--skip-tests` records explicit deferral of kernel fixtures and RPM checks;
source signatures, hashes, payload/privacy checks and profile admission remain
mandatory. Sources without explicit test-deferral support are refused. Default
builds retain their tests. This preparation did not invoke the command above or
build an image. The source RPM was produced separately and submitted to COPR.

The request, producer/cache identity and output manifest carry the selected
profile, source commit and native-config hash. The cache also separates builds
with deferred tests from builds with tests enabled. RPM version/release is
read separately from the exact `kernel-uname-r` capability; KVM's `-kvm` suffix
belongs to the Image/module/bundle ABI. Image composition selects only the
matching local family and preserves ordinary composition's KVM exclusions.
Neither profile installation nor this builder activates a connected device.

`el2-require` checks existing EL2 on primary and secondary entry. It parks on
EL1 and never performs a firmware-exit call. The historical EL1 firmware result
therefore remains a physical blocker. `el2-exit-experimental` is explicitly
refused: there is no accepted exact Uke firmware service, all-CPU return or
RAM/DMA/SMMU ownership contract. No allowlist entry was invented. Early debugger
registers do not provide persistent failure logs or recover a non-returning SMC.

The existing native probe and KVM-only Linux guest tools on
`main` retain the isolated EL2/KVM acceptance tools. No guest test
was run. Binder/BinderFS preparation supports a later original-Fedora Waydroid
trial; it does not establish Android, GPU or container acceptance. The upstream
Python container startup service needs a project policy decision before any
Waydroid installation. Preserve the accepted kernel/modules and physical
recovery route before any separately authorized activation.

## Hosted Fedora images

The standard workflow verifies four separate archives before any release
decision. The custom workflow produces development artifacts only.

## Cohort compatibility, 30 October 2026

The fresh-root cohort gate uses the producer's RPM family, version-release and
Fedora dist suffix separately from the module ABI. A normal kernel uses the
base package family and identical RPM/module release; `el2-require` uses the
`-kvm` family and a module ABI ending in `-kvm`. The request, producer and
manifest must agree. Fedora 44/45 producer suffixes must match the requested
target; Rawhide retains its worker-resolved suffix. This does not remove the
entrypoint's existing restriction on stable-Fedora image composition.

The signed repository route also records the canonical extracted kernel,
configuration, module and DT inventory before deleting its temporary extraction.
The installed root must match those bytes and the producer RPM identities.
Missing metadata is refused rather than interpreted as a legacy default.
Synthetic tests cover both profiles across three Fedora target labels,
metadata mismatches and failed/partial traversal. They do not build packages,
run a VM or qualify EL2 entry, firmware, boot or rollback.
# Runtime language payloads

Every Fedora core and desktop transaction overrides the container RPM language
filter with `%_install_langs all` and persists that policy in the target root.
The host audits declared, non-documentation RPM translation files, the installed
Turkish UTF-8 locale and the Turkish catalogs used by each desktop's setup/login
path. `glibc-all-langpacks` in an RPM inventory is insufficient evidence.

Frozen cores require a sealed language-audit receipt and another payload check
after extraction. A core produced with stripped translations must be rebuilt;
installing a desktop does not restore files from already-installed core RPMs.
Language receipts accompany future image diagnostics. Existing r1 release bytes
are unchanged by this source correction.

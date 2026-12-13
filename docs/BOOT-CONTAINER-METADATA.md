# Uke boot v4 version metadata

6 November 2026. A canonical Android v4 GKI container has `os_version=0`;
[AOSP stores Android version information in AVB properties](https://source.android.com/docs/core/architecture/bootloader/boot-image-header).
That format rule alone does not establish Uke bootloader compatibility. The
bootloader must actually load usable OS-version and security-patch properties.

Pinned Qualcomm ABL `aef4e86045bd151a54d33bab8ae5e8e62462a8f4`,
`QcomModulePkg/Library/avb/VerifiedBoot.c`, prefers loaded boot VBMeta,
otherwise primary VBMeta. Missing properties fall back to the header; zero
then returns EFI_INVALID_PARAMETER. Invalid present properties fail directly.
Its `libavb/avb_slot_verify.c` skips chained descriptors under
VERIFICATION_DISABLED, so a footer alone cannot supply that path. This is
source evidence; the exact fitted Uke ABL binary has not been matched.

The codecs retain canonical zero-version `create` and `pack`. The explicit
`create-bootloader-compat` command emits the previously booted Uke header
encoding 570425768. Only four header bytes differ from canonical output; the
kernel, root selector, capacity and malformed-input guards are unchanged.
This opaque compatibility input is not an Android/Linux security claim. The
private userdata/VRR exporter explicitly selects this mode. Its header policy
must agree with the full kernel producer; do not publish an independently
rebuilt boot image over another release's modules.
The retained value was previously booted on the development tablet; the
reporter's different firmware cohort still needs its own physical acceptance.

COPR 11267985 qualified the earlier zero-header implementation and all 24
original/mutation controls. Its text receipt is recorded in
`manifests/issue14-boot-header-20261105.json`; the temporary package is retired.
That historical qualification does not qualify the later compatibility mode.
COPR 11269027 qualified the final kernel and builder codecs, explicit
compatibility profiles, independent AOSP/Qualcomm checks and production-updater
integration in all four compiler/sanitizer modes. Both intended refusal mutants
failed for the expected reasons. The trusted signed text receipt matches 25
current source/test/factory files. Exact hashes and scope are in
`manifests/issue14-boot-metadata-20261106.json`. Native compilation takes place in COPR, never on the tablet.

The reporter's working linuxgamer R1 uses builder
`6acd2db2a4c1677c45e7046e228bf416d46bf35e`,
[`build-fedora44-boot-a.sh`](https://github.com/linuxgamer/uke-fedora-builder/blob/6acd2db2a4c1677c45e7046e228bf416d46bf35e/build-fedora44-boot-a.sh).
Its actual boot image has a zero header and an unsigned AVB hash footer.
The script packs a reviewed stock template, then generates a new descriptor
with its original properties and rollback input. This is not an OEM signature.
Never copy another image's descriptor or alter VBMeta to test a Fedora image.

Full cumulative12207/COPR 11268117 delivered the zero-only change in both
production inputs. The boot attempt returned to12206; raw A remained intact
and B exactly matched12207. Both slots' primary VBMeta flags are3. A supplies
boot 17/2026-01-01 properties; B supplies neither. This fits the generic source
failure path, but concurrent audio/CAMCC changes and absent failed pstore
prevent attributing the physical failure to one instruction.

The separate metadata follow-up adds a native unsigned-AVB writer and guarded
updater support. It remains source work until the complete runtime package,
producer dependency, source inventory and full cumulative kernel pass their
own delivery gates. No footer-producing image is enabled here. The existing
explicit compatibility candidate remains in the coordinator's single queue.
[Issue14](https://github.com/MCC45TR/uke-linux/issues/14) still requires a matched
boot/root/module retest on the reporter's Pad7; source tests do not close it.

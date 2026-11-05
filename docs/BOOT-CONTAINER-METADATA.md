# Uke boot v4 version metadata

5 November 2026. The kernel and image-builder codecs must write
`os_version=0` when creating or repacking an Android v4 container for the Uke
GKI bootloader path. [AOSP specifies this for Android 13+ GKI devices](https://source.android.com/docs/core/architecture/bootloader/boot-image-header);
Android version information belongs in AVB properties. Do not hard-code an
Android release in the Fedora container or inherit it from a packing template.

Keep inspection of historical nonzero headers available. The change preserves
the kernel payload, partition capacity, root and private VRR selectors, and
existing malformed-input/signature refusals. Tests cover zero-version create
and pack paths, legacy-template normalization and all existing root/cohort
checks. Run native compilation in COPR rather than on the tablet.

COPR 11267985 passed both actual codecs in GCC/Clang ordinary and ASan+UBSan
modes, all 24 required original/mutation controls and the existing builder
cohort/private-VRR checks. The signed text-only result and exact source capsule
are identified in `manifests/issue14-boot-header-20261105.json`. The temporary
check packages were retired after preserving their reproducible evidence.

The working linuxgamer R1 reference uses builder
`6acd2db2a4c1677c45e7046e228bf416d46bf35e`,
[`build-fedora44-boot-a.sh`](https://github.com/linuxgamer/uke-fedora-builder/blob/6acd2db2a4c1677c45e7046e228bf416d46bf35e/build-fedora44-boot-a.sh).
Its actual boot image has a zero version field and an unsigned AVB hash footer.
The reference packs a reviewed stock template and then appends the footer;
reading the codec's unused `create` default alone misses that release behavior.
An unsigned footer is a separate candidate and must describe the newly produced
image, with independently reviewed stock properties and rollback information.
Do not transplant another image's descriptor or change vbmeta to test it.

This corrects container metadata; it does not establish the cause or resolution
of [issue 14](https://github.com/MCC45TR/uke-linux/issues/14). The affected Pad 7
still requires a matched boot/root module cohort and physical retest. The
kernel's `docs/ISSUE-14-BOOT-COMPARISON.md` records exact artifact hashes,
source comparisons and the cumulative delivery boundary.

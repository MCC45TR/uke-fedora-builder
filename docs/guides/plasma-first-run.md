# Plasma first-run image preparation

15 October 2026. Offline Fedora Rawhide AArch64 composition; this recipe has
not passed a graphical first-run or tablet boot test. It does not change the
currently published Alpha 1 download.

The package selection in `configs/images/plasma-rawhide.json` references the
original Fedora applications selected for the Nabu desktop, excluding Nabu
hardware packages. It adds original `plasma-setup`, `dnf5-plugins` and
`power-profiles-daemon`. Chromium, Discover with its PackageKit backend,
Dolphin with `kio-admin`, KWrite, Okular, Gwenview, Spectacle, KScreen, KDE
Connect, the virtual keyboard and system settings remain distribution packages.
No KDE application is cloned or rebuilt.

In a disposable AArch64 composer, install the selected signed RPMs into an
offline Alpha root while retaining its matched Uke kernel and Mesa tuple.
Then run these host helpers with that root as the argument:

```sh
bash src/image/prepare-plasma-setup.sh OFFLINE_ROOT
bash src/image/prepare-copr.sh OFFLINE_ROOT
bash tests/plasma-setup-lifecycle.sh OFFLINE_ROOT
```

The first helper removes the generic Alpha account and its automatic login and
passwordless sudo rules. It refuses unexpected ordinary accounts. Root remains
locked. Original Plasma Setup creates the user's account; Fedora's passworded
`wheel` sudo policy applies. The composer explicitly sets `[Accounts] UserGroups=wheel`
in `/etc/xdg/plasmasetuprc` through the original KConfig tool, so the created
account receives administrative access. The reserved `plasma-setup` system account is only
for the setup wizard. The helper deliberately resets the first-run flag and is
for a fresh image, never an installed tablet filesystem.

The original setup service runs before SDDM when `/etc/plasma-setup-done` is
absent. Offline tests cover its boot utility and service condition, including a
retry before completion. They do not prove graphical account creation or
recovery from an account-creation error. Verify those paths in a disposable
guest before replacing the release image, including `id USER`, `visudo -c`
and `sudo -l -U USER` after account creation. The user must be in `wheel`
and the policy must permit password-authenticated administrative commands.

The existing development COPR is enabled with its pinned signing key and a
standard repository ID recognized by `dnf copr list`. Kernel packages remain
excluded: the existing COPR raw Image cannot replace a matched Android boot
image. The native boot updater requires separately versioned modules and a
complete validated boot bundle before a DNF transaction may activate it.

Before publication, repeat original-RPM byte admission, privacy, SELinux,
EXT4/sparse readback and matched boot/module checks. Remove caches, generated
keys, account backups and machine identity. Do not shrink the application
selection silently to meet a hosting limit. Each GitHub release asset must be
under 2 GiB; a larger direct system `.img` needs an agreed delivery method.
Public firmware provisioning and firmware-dependent hardware acceptance remain
separate. Installing a power manager does not establish working power profiles,
charging or suspend.

## Disk encryption during Plasma Setup

Use an ext4 image with the signed Dev kernel or the supported Stable
7.3.9-72 snapshot. The initial filesystem is plain ext4. Back up your data
before installation. A standard installation preserves the other boot slot.
Both slots must be bootable and have their matching kernel tools installed
in the new system. If one is missing, defer encryption and use Uke Control
after a signed update has restored compatibility.

For a **fresh Fedora-only Dev Plasma installation**, the builder workflow
offers `fastboot_both_slots`. The standard Fedora workflow offers
`plasma_both_slots` for Rawhide Dev with `singb`. Both default to off. Installing that ZIP replaces
both boot and DTBO slots, super and userdata. It removes the previous boot
fallback. Use it only with an independent recovery path and verified backups.
Follow the installation instructions inside the matching archive.

Connect external power and check the required battery level on the disk
encryption page. The page uses an account password of 12–24 characters for
recovery. Otherwise enter a separate recovery password in that range. Save
it securely. Later account password changes do not change the recovery key.
Select **Encrypt after setup** and finish within five minutes. Leave power
connected through the restart. **Set up later** leaves the partition plain.

After signing in, check Storage in Uke Control before saving sensitive data.
A completed account setup alone does not establish encryption. On a terminal,
`findmnt -nro SOURCE /` should resolve to the active `uke-root` mapping and
`sudo cryptsetup status uke-root` should report LUKS2. Check again after
another normal boot. The hardware key normally unlocks Linux at startup.
With an unlocked bootloader another system on this tablet may also request
that key. The login password remains necessary to sign in.

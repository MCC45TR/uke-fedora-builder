%global device_dir src/device/xiaomi/uke
%global control_dir %{device_dir}/recoveryctl

Name:           uke-recoveryctl
Version:        3.22.2
Release:        1%{?dist}
Summary:        Uke Linux Recovery, storage inspection and backup tools
License:        Apache-2.0 AND MIT
URL:            https://github.com/MCC45TR/orangefox_device_xiaomi_uke
Source0:        %{name}-%{version}.tar.xz
ExclusiveArch:  aarch64
BuildRequires:  cmake gcc-c++ ninja-build openssl-devel zlib-devel xz-devel libzstd-devel
BuildRequires:  bash coreutils diffutils findutils gawk grep jq sed tar xz
BuildRequires:  rust gcc libdrm-devel freetype-devel libxcrypt-devel google-noto-sans-fonts
# Tools bundled into the kernel-independent Recovery runtime archive.
# Standalone networking uses stock Fedora tools in a private tmpfs root.
BuildRequires:  binutils cpio cryptsetup e2fsprogs kmod openssl rsync util-linux zstd
BuildRequires:  libturbojpeg.so.0()(64bit) libwebp.so.7()(64bit)
BuildRequires:  NetworkManager NetworkManager-wifi wpa_supplicant dbus-daemon iproute
BuildRequires:  openssh openssh-server openssh-clients crypto-policies pam
Requires:       google-noto-sans-fonts
Requires:       /usr/bin/sha256sum
Requires:       /usr/bin/base64
Requires:       /usr/bin/jq /usr/bin/systemctl /usr/bin/rpm
Requires:       /usr/bin/rpmkeys /usr/bin/dnf5 /usr/bin/bash /usr/bin/lsblk
# recovery --compose adds the target kernel's modules on the device.
Requires:       /usr/bin/zstd /usr/bin/modprobe /usr/bin/modinfo /usr/bin/depmod

%description
Native Fedora command-line tools for inspecting Uke storage and creating,
verifying and restoring exact chunked backups. The Fedora build can run
from an independent recovery root with a persistent operation coordinator.

%prep
%autosetup
sha256sum --check --strict --quiet SOURCE-FILES.sha256
grep -Fxq 'inline constexpr char recoveryctl_version[] = "%{version}";' %{control_dir}/release.hpp

%build
%set_build_flags
cmake -S %{control_dir} -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DBUILD_TESTING=OFF -DUKE_JSONCPP_SOURCE="$PWD/vendor/jsoncpp"
ninja -C build %{?_smp_mflags} uke-recoveryctl
bash linux-recovery/build.sh "$PWD/recovery-out"
SOURCE_DATE_EPOCH=0 bash linux-recovery/runtime.sh recovery-out/recovery \
    /usr/share/fonts/google-noto/NotoSans-Regular.ttf "$PWD/runtime-out"

%install
install -Dm0755 linux-recovery/uke-recovery-info %{buildroot}%{_bindir}/uke-recovery-info
install -Dm0644 linux-recovery/artwork/uke-recovery.svg %{buildroot}%{_datadir}/icons/hicolor/scalable/apps/uke-recovery.svg
install -Dm0755 build/uke-recoveryctl %{buildroot}%{_bindir}/uke-recoveryctl
install -Dm0755 recovery-out/recovery %{buildroot}%{_libexecdir}/uke-recovery/recovery
install -Dm0644 -t %{buildroot}%{_datadir}/uke-recovery runtime-out/runtime.cpio.zst \
    runtime-out/modules runtime-out/network-modules
install -Dm0644 linux-recovery/uke-recovery-firmware.service %{buildroot}%{_prefix}/lib/systemd/system/uke-recovery-firmware.service
install -d -m0700 %{buildroot}%{_localstatedir}/lib/uke-recovery
install -d %{buildroot}%{_prefix}/lib/systemd/system/multi-user.target.wants
ln -s ../uke-recovery-firmware.service %{buildroot}%{_prefix}/lib/systemd/system/multi-user.target.wants/uke-recovery-firmware.service
install -Dm0644 -t %{buildroot}%{_prefix}/lib/systemd/system linux-recovery/uke-recovery-sync.service linux-recovery/uke-recovery-sync.timer
install -d %{buildroot}%{_prefix}/lib/systemd/system/timers.target.wants
ln -s ../uke-recovery-sync.timer %{buildroot}%{_prefix}/lib/systemd/system/timers.target.wants/uke-recovery-sync.timer

ln -s ../libexec/uke-recovery/recovery %{buildroot}%{_bindir}/ukerec

%check
(cd linux-recovery && g++ -std=c++20 -Wall -Wextra -Werror po/check.cpp -o ../recovery-out/catalog-test)
recovery-out/catalog-test
grep -Fxq zram runtime-out/modules
bash -n linux-recovery/uke-recovery-info
bash linux-recovery/uke-recovery-info --help | grep -F "display input wifi"
if bash linux-recovery/uke-recovery-info bad-option; then exit 1; fi
awk '/^qrtr$/{q=NR} /^pmic_glink$/{p=NR} END{exit !(q && p && q<p)}' runtime-out/modules
recovery-out/health-test
recovery-out/light-test
recovery-out/disk-test
recovery-out/install-test
recovery-out/ui-test
UKE_REQUIRE_CODECS=1 recovery-out/tests --test-threads=1
recovery-out/recovery --preview 99 /usr/share/fonts/google-noto/NotoSans-Regular.ttf
test "$(recovery-out/recovery --version)" = "Uke Recovery 3.22.2"
zstd -dc runtime-out/runtime.cpio.zst | cpio -it --quiet > runtime-out/files
for lib in libturbojpeg.so.0 libwebp.so.7; do
    grep -Fxq "lib64/$lib" runtime-out/files
    grep -Fxq "guest/usr/lib64/$lib" runtime-out/files
done
for f in init dev/console bin/kmod bin/e2fsck bin/mke2fs bin/mkswap etc/mke2fs.conf bin/cryptsetup font.ttf modules network-modules guest/usr/bin/sshd guest/usr/bin/unix_chkpwd guest/usr/lib64/security/pam_unix.so guest/usr/libexec/openssh/sshd-auth guest/usr/bin/NetworkManager guest/usr/bin/uke-guest-shell; do
    grep -Fxq "$f" runtime-out/files
done
if grep -q '^lib/modules/' runtime-out/files; then exit 1; fi
for option in --stage --boot-key --run-trial --request-trial --capture-reboot --network-broker --shell-broker --slot-broker --repair-broker --mtp-broker; do
    rc=0
    recovery-out/recovery "$option" || rc=$?
    test "$rc" = 64
done
binary=%{buildroot}%{_bindir}/uke-recoveryctl
test "$("$binary" --version)" = "uke-recoveryctl %{version}"
mkdir -m 0700 -- "$PWD/check"
export TMPDIR="$PWD/check"
export URE_OPERATION_COORDINATOR="$PWD/check/coordinator"
case "$(stat -f -c '%%T' "$TMPDIR")" in
    ext2/ext3|ext4|btrfs|f2fs|xfs)
        UKE_RECOVERYCTL_BINARY="$binary" bash tests/check-backup.sh
        ;;
    *)
        # A build chroot can use a volatile overlay. Exercise the actual
        # rejection without weakening the durable on-device coordinator.
        printf 'source fixture\n' > "$TMPDIR/source"
        "$binary" backup plan source --root "$TMPDIR" --profile fixture \
            --output "$TMPDIR/plan" > "$TMPDIR/planned.json"
        if "$binary" backup capture "$TMPDIR/plan" --root "$TMPDIR" \
            --journal "$TMPDIR/store" > "$TMPDIR/refused.json"; then
            exit 1
        fi
        jq -e '.result == "error" and .error.code == "ownership-unavailable"' "$TMPDIR/refused.json" >/dev/null
        test ! -e "$TMPDIR/store"
        ;;
esac

%posttrans
if [ -d /run/systemd/system ] && [ -e /proc/device-tree/compatible ] && [ -f /var/lib/senemos/kernel-update/lock ]; then
    /usr/bin/systemctl daemon-reload && /usr/bin/systemctl --no-block start uke-recovery-sync.service || :
fi

%files
%{_bindir}/ukerec
%license linux-recovery/LICENSE
%{_datadir}/icons/hicolor/scalable/apps/uke-recovery.svg
%{_libexecdir}/uke-recovery
%{_datadir}/uke-recovery
%dir %attr(0700,root,root) %{_localstatedir}/lib/uke-recovery
%{_prefix}/lib/systemd/system/uke-recovery-firmware.service
%{_prefix}/lib/systemd/system/multi-user.target.wants/uke-recovery-firmware.service
%{_prefix}/lib/systemd/system/uke-recovery-sync.service
%{_prefix}/lib/systemd/system/uke-recovery-sync.timer
%{_prefix}/lib/systemd/system/timers.target.wants/uke-recovery-sync.timer
%license %{control_dir}/LICENSE-APACHE vendor/jsoncpp/LICENSE
%doc SOURCE-REVISIONS linux-recovery/COMMANDS.md linux-recovery/RESCUE.md linux-recovery/SHELL.md linux-recovery/DIAGNOSTICS.md linux-recovery/FILETOOLS.md linux-recovery/DISKS.md linux-recovery/RAW.md linux-recovery/MEMORY.md
%{_bindir}/uke-recoveryctl
%{_bindir}/uke-recovery-info

%changelog
* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.22.2-1
- Defer automatic sync during other boot work.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.22.1-1
- Permit the read-only slot check during Recovery synchronization.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.22.0-1
- Synchronize signed Recovery userspace across both compatible boot slots.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.21.0-1
- Keep Wi-Fi active for ADB, file sharing and sideload.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.20.0-1
- Separate the RAM terminal from background services and support swipe-up dismissal of Quick settings.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.19.0-1
- Batch touch input, add login ADB controls and verify Dev Plasma dual-slot factory ZIP.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.18.0-1
- Add quick settings, display modes, screen capture shortcuts and swipe unlock.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.17.0-1
- Correct automatic orientation and show a brief preview on touch keys.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.16.0-1
- Support single ambient light sensors, resume on wake and rotate on tilted stands.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.15.2-1
- Bound diagnostic reads and start the first-frame watchdog before reading battery state.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.15.1-1
- Restart on early Uke identity and mount errors and record bootconfig counters.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.15.0-1
- Support SuperSpeed Plus USB sessions and aligned ADB sideload transfers.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.14.0-1
- Preview Fastboot layouts in RAM and check online Fedora profiles and repositories.
- Save display preferences for the authenticated network owner.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.13.0-1
- Reconnect after login, animate gestures and preview Fastboot profiles.
- Correct sensor registry paths, charging badges and installation age.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.12.0-1
- Localize every Grafit screen and share shaped glyphs across languages.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.11.0-1
- Add memory controls, USB partition tools, raw image backups and more localizations.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.10.1-1
- Isolate temporary network state while retaining saved Wi-Fi profiles.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.10.0-1
- Follow lock screen gestures and keep USB host negotiation responsive.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.9.0-1
- Store UI preferences, add local monitoring, disk and repair views, and expand the file manager, terminal and translations.

* Sun Dec 27 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.8.0-1
- Expand the Rust console, system inspection and authenticated file manager.
- Add local previews, encrypted files, ZIP operations and reviewed USB image writes.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.7.1-1
- Load Qualcomm SoC identity for SSC and diagnose serial service startup.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.7.0-1
- Add Rust diagnostics, Fedora repair, file transfer, backup inspection and guarded USB partitioning.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.6.0-1
- Reuse unlocked local sessions, add serial reboot controls and restore the sensor and torch suppliers.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.5.0-1
- Default to local login when available and separate screen timeout from session lock.
- Keep display controls and file access available alongside network services.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.4.0-1
- Verify, audit and stage pinned Uke firmware ZIPs received by USB or ADB.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.3.0-1
- Manage offline files and wireless networking separately, extend shell controls
- Recognize Senemos development builds and handle short output pipes
* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.2.1-1
- Close the parent copies of DNF output pipes before waiting for EOF.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.2.0-1
- Run files alongside network services, add ukerec, diagnostics and rotation controls.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.1.2-1
- Release the serial worker copy of the read-only system mount before starting Wi-Fi.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.1.1-1
- Use the target C character type when preparing temporary SSH passwords.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.1.0-1
- Offer a touchscreen-approved five-minute Fedora password login and a switch to SSH key-only access
- Add independent RAM networking, temporary SSH credentials and verified USB or ADB installation of the 24 December Stable fastboot ZIP.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 3.0.0-1
- Run serial and networking in the background, add a Rust RAM shell and touchscreen SSH pairing

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.8.0-1
- Authorize serial and ADB once on the tablet, expose limited diagnostics and wait for Wi-Fi before scanning.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.7.0-1
- Restore counter time, verify ADSP firmware, diagnose login and select CPU policy.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.6.0-1
- Load QRTR before the display stack and include the kernel module helper.
- Add unprivileged diagnostics and support Recovery-specific SSH keys.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.5.1-1
- Allow reboot to Recovery under a kernel that accepts an independent
  Recovery when the slot's carrier was composed for that kernel.
- Store composed modules as plain .ko and fail the build when the runtime
  archive carries modules.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.5.0-1
- Ship a kernel-independent Recovery runtime archive and compose a carrier
  for a given installed kernel with recovery --compose.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.4.2-1
- Fix a hang when a Recovery log write fails and restart to Fedora with a
  record if the interface does not start within 90 seconds.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.4.1-1
- Write the Recovery log once more after the modules load.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.4.0-1
- Keep Recovery's own bounded log on persist and add uke-recoveryctl recovery-log.
- Replace the userdata panel report and stop writing to pstore.

* Sat Dec 26 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.3.0-1
- Add an opt-in, single-use report when the display fails before the first frame.

* Fri Dec 25 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.2.2-1
- Check the display bridge chain and request normal boot if the panel cannot initialize.

* Thu Dec 24 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.2.1-1
- Accept consistent bootloader and kernel slot evidence. Verify the full Recovery record and report boot blockers.

* Thu Dec 24 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.2.0-1
- Group repair, backup, storage and settings by task. Add status indicators and shortcuts.

* Thu Dec 24 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.1.0-1
- Add authenticated USB modes, maintenance, archive and backup tools to standalone recovery.

* Thu Dec 24 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 2.0.0-1
- Run Recovery exclusively from initramfs and remove Fedora login hooks.

* Thu Dec 24 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.8.1-1
- Recovery 1.7.1 accepts OpenSSH banner comments before the verified host key.

* Thu Dec 24 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.8.0-1
- Add Recovery 1.7.0 Wi-Fi, verified GitHub downloads, DNF repair and SSH.

* Thu Dec 24 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.7.0-1
- Add Recovery 1.6.0 with a separately authenticated writable repair shell.
- Detect installed layouts, display physical partitions and guard local GPT changes.

* Thu Dec 24 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.6.0-1
- Add Recovery 1.5.0 with a restricted chroot and verified slot trials.
- Add automatic brightness, standalone torch and signed layout checks.

* Wed Dec 23 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.5.1-1
- Release display and font resources when leaving Recovery 1.4.1.
- Fix channel alias recognition and the backup verification error code.

* Wed Dec 23 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.5.0-1
- Add Recovery 1.4.0 with responsive Grafit panels, keyboard and idle lock.
- Add authenticated home file tools, verified USB copies and read-only MTP.
- Show local kernel channels, health, diagnostic summaries and layout plans.

* Wed Dec 23 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.4.0-1
- Support Volume Up during startup and the systemd recovery reboot parameter.

* Tue Dec 22 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.3.1-1
- Accept a previously installed local firmware RPM in a single-upgrade preview.

* Tue Dec 22 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.3.0-1
- Follow desktop language, show tablet identity and add a local terminal.

* Tue Dec 22 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.2.1-1
- Support a missing bootloader slot suffix with Uke Control image verification.

* Tue Dec 22 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.2.0-1
- Select Linux Recovery explicitly, use SensorProxy and add guarded MTP.

* Tue Dec 22 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.1.1-1
- Fix keyboard navigation and countdown in Recovery 1.0.1.
- Isolate the pre-login service from the full host /etc tree.

* Tue Dec 22 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.1.0-1
- Add Linux Recovery 1.0.0 and a guarded one-boot display trial.

* Thu Dec 03 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.0.0-1
- Package the native storage and backup CLI for Fedora recovery.

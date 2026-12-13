# Retain an approved Fedora userspace package cohort

The host-side builder tool records the exact Fedora RPMs from an approved
userspace snapshot. Use it before replacing Mesa, KWin or firmware packages
whose original versions may disappear from a Rawhide mirror. It requires Bash,
RPM, DNF5 and coreutils on a Fedora development host.

1. Supply a consistent offline copy of `/usr/lib/sysimage/rpm` under
   `APPROVED_ROOT`. The copied database supplies the installed package identities
   and the trusted RPM keys. Use the actual package names on the approved image.
   For example, some Uke images use `uke-mesa` with Fedora KWin.
2. Generate a list of exact package versions, including installed recursive
   dependency providers. Acquire the matching signed binary RPMs from the
   existing package sources into `RPM_DIR`. Supply a byte limit that leaves
   room for the filesystem's operating reserve and the temporary database copy.
3. Capture the cohort under a new bundle path and save the printed manifest
   digest separately. A missing exact RPM, ambiguous input or untrusted package
   leaves no published bundle.
4. Before rollback, run the DNF test transaction against a consistent copy of
   the newer RPM database. This checks the retained packages against what is
   actually installed on that image. DNF uses the copied keyring, the bundle
   files and an empty repository directory.

```bash
tools=scripts/userspace-rollback.sh
"$tools" inventory "$APPROVED_ROOT" aarch64 uke-mesa kwin uke-firmware
"$tools" capture "$APPROVED_ROOT" aarch64 "$RPM_DIR" "$BUNDLE" "$MAX_BYTES" \
  uke-mesa kwin uke-firmware
"$tools" preview "$CURRENT_ROOT" "$BUNDLE" "$APPROVED_MANIFEST_SHA"
```

Run the preview in a disposable Fedora environment with permission to run
DNF's test transaction. On a development PC with unprivileged user namespaces,
`unshare -Ur --` can provide those permissions. Supply snapshots from systems
where no package transaction was in progress when the copy was made. Keep the
archive local and unchanged while running the preview.

The bundle contains binary RPMs and a SHA-256 manifest. Kernel, bootloader,
rescue and boot package names are outside its scope. Configuration and
persistent application data remain outside the RPM bundle. A successful
preview confirms package resolution and the RPM transaction check. Actual
restoration and desktop session acceptance require a separate approved device
operation.

The host contract test at `tests/userspace-rollback.sh` accepts two existing
signed versions of the same dependency-free Fedora RPM and the corresponding
trusted signing key files.

- [DNF5 installroot](https://dnf5.readthedocs.io/en/stable/misc/installroot.7.html)
- [DNF5 transaction flags and package verification](https://dnf5.readthedocs.io/en/stable/dnf5.conf.5.html)

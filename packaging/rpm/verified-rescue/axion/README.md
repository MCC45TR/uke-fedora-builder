# AxionOS dedicated rescue verifier input

`prepare-verifier.sh` takes the exact executable extracted from the project-
signed `uke-verified-rescue-unstable-7.3.6-32.fc46.aarch64` RPM and produces the
verifier source for the existing rescue provider. Its `verify-axion` command
checks a schema-two carrier and independently pinned slot B context using the
native signed enrollment verifier. It keeps the historical schema-one `verify`
and `open` paths.

The provider build must pass the exact carrier, recipe, independent context
and its pinned SHA-256, signed enrollment directory and native verifier to
`verify-axion` for the slot B profile. Set the context from the approved
readback of the complete Super layout. The context identifies the enrolled
extent and the trusted production SPKI, cohort, kernel and boot artifacts.
The early shared-boot rescue path opens the enrolled extent. This package
verifier reads and validates its carrier input.

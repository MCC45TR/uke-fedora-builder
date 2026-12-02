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

Apply `axion-provider.spec.patch` to `uke-verified-rescue.spec` from the
matching signed `7.3.6-32.fc46` SRPM. Its preimage has SHA-256
`8481d70fc44d6c4a051308ed00eeed45106003981254771e9d4af3791ca98718`.
Use `git apply --check --unidiff-zero` before applying with the same option.
The optional `uke_axion_context_sha256` build macro identifies the
independently pinned context file. Stage the verifier wrapper and patch
as Source1 and Source2. The existing Source0 archive provides the default
rescue alongside the additional `axion-b` capsule, signed enrollment,
canonical context, measured LP receipt and approved host verifier.
The default provider and its installed paths remain available when the
macro is absent. This recipe belongs to the independent rescue release.

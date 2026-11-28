# Singleboot super and protected-storage source checks

This source snapshot preserves the opt-in early super policy, physical UFS
selection, logical extent verification, rescue and swap mapping, and first
boot provisioning candidate. The scripts share their pinned layout and
inspector. Check the role and refusal paths with
`bash tests/early-super-policy.sh` from this directory. The mapper fixture
requires an independently owned disposable loop device with the Uke test
layout and original liblp and Linux device-mapper tools.

`tests/tpm2-luks-recovery.sh` uses a private software TPM and regular files.
`scripts/verify-hwkm-cross-boot.sh` compares two read-only HWKM reports.
The source checks remain independent of the default Fedora image producer.

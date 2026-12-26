#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Preserve the cumulative board config. Accept an external recovery initramfs.
set -euo pipefail
test -s "$1"
grep -qx 'CONFIG_INITRAMFS_SOURCE=""' "$1"
sed -e 's/^CONFIG_INITRAMFS_FORCE=y/# CONFIG_INITRAMFS_FORCE is not set/' \
    -e 's|^CONFIG_CMDLINE=.*|CONFIG_CMDLINE="rdinit=/init root=PARTLABEL=linux ro rootfstype=ext4,f2fs,xfs,btrfs noresume console=tty0 console=ttyAMA0 consoleblank=0 panic=0 regulator_ignore_unused clk_ignore_unused pd_ignore_unused msm.separate_gpu_kms=1"|' "$1"

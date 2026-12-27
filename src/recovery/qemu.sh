#!/usr/bin/bash
# SPDX-License-Identifier: MIT
set -euo pipefail
q=${SENEMOS_VM_ROOT:?}
log=$(mktemp)
trap 'rm -f "$log"' EXIT
LD_LIBRARY_PATH="$q/usr/lib64" timeout -k 3 90 "$q/usr/bin/qemu-system-aarch64" \
 -L "$q/usr/share/qemu" -machine virt -cpu max -smp 2 -m 1536 -nographic \
 -monitor none -nic none -no-reboot -kernel "$1/Image" -initrd "$2" \
 </dev/null >"$log" 2>&1 || { tail -40 "$log";exit 1; }
grep -aF 'PASS Uke Recovery 3.20.0 ARM64 init' "$log"
! grep -aE 'Oops:|Kernel panic|WARNING: CPU:' "$log"

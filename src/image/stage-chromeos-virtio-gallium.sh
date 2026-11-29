#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'ChromeOS Gallium capsule: %s\n' "$*" >&2; exit 1; }

[[ $# == 3 && -f $1 && -f $2 && ! -e $3 && ! -L $3 ]] ||
    fail "usage: ${0##*/} VERIFIED_ROOT_A CHECKED_AARCH64_GALLIUM NEW_OUTPUT_DIR"
root_image=$(realpath -e -- "$1")
candidate=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
library=/usr/lib64/libgallium_dri.so
egl=/usr/lib64/libEGL.so.1.0.0
bytes=$(stat -c %s "$candidate")
(( bytes > 0 && bytes <= 67108864 )) || fail 'invalid library size'
available=$(df -B1 --output=avail -- "${output%/*}" | tail -n1)
(( available >= 4 * bytes + 268435456 )) || fail 'insufficient staging space'

work=$(mktemp -d -- "${output%/*}/.gallium.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd -- "$work"
mkdir data result
debugfs -R "dump $library original.so" "$root_image" > reference.log 2>&1
debugfs -R "dump $egl egl.so" "$root_image" >> reference.log 2>&1
debugfs -R "ea_get -f context $library security.selinux" "$root_image" >> reference.log 2>&1
[[ -s original.so && -s egl.so && -s context ]] || fail 'incomplete reference library files'
for file in original.so egl.so "$candidate"; do
    readelf -h "$file" > elf-header
    grep -Eq 'Machine:[[:space:]]+AArch64$' elf-header || fail 'expected an AArch64 library'
done
readelf -d "$candidate" > dynamic
grep -Eq '\(SONAME\).*\[libgallium_dri\.so\]$' dynamic || fail 'expected the ChromeOS Gallium SONAME'

exports() {
    readelf --dyn-syms --wide "$1" | awk '
        $1 ~ /^[0-9]+:$/ && $7 != "UND" && $5 ~ /^(WEAK|GLOBAL)$/ && $6 ~ /^(PROTECTED|DEFAULT)$/ {
            if ($8 ~ /@@/) {split($8, symbol, "@@"); print symbol[1]}
            gsub(/@@/, "@", $8); print $8
        }' | sort -u
}

exports original.so > original.exports
exports "$candidate" > candidate.exports
readelf --dyn-syms --wide egl.so | awk '$1 ~ /^[0-9]+:$/ && $7 == "UND" && $8 != "" {print $8}' |
    sort -u > egl.imports
comm -12 egl.imports original.exports > result/egl.required-symbols
grep -Eq '^driCreateNewScreen3(@[^[:space:]]+)?$' result/egl.required-symbols || fail 'expected the R158 DRI screen entry point'
comm -23 result/egl.required-symbols candidate.exports > missing
if [[ -s missing ]]; then
    cat missing >&2
    fail 'the candidate lacks required EGL imports'
fi

install -m644 "$candidate" data/libgallium_dri.so
blocks=$(( (bytes + 4095) / 4096 + 4096 ))
mke2fs -q -F -t ext4 -b 4096 -d data result/gallium.ext4 "$blocks"
debugfs -w -R 'ea_set -f context /libgallium_dri.so security.selinux' result/gallium.ext4 > capsule.log 2>&1
debugfs -R 'ea_get -f captured-context /libgallium_dri.so security.selinux' result/gallium.ext4 >> capsule.log 2>&1
cmp context captured-context || fail 'the SELinux label differs from ROOT-A'
debugfs -R 'dump /libgallium_dri.so captured.so' result/gallium.ext4 >> capsule.log 2>&1
cmp "$candidate" captured.so || fail 'readback of the Gallium library differs'
e2fsck -fn result/gallium.ext4
printf '%s\n' "$(sha256sum original.so | cut -d ' ' -f1)" > result/original-gallium.sha256
printf '%s\n' "$(sha256sum captured.so | cut -d ' ' -f1)" > result/candidate-gallium.sha256
(cd result && sha256sum gallium.ext4 original-gallium.sha256 candidate-gallium.sha256 egl.required-symbols > SHA256SUMS)
mv -nT -- result "$output"
[[ ! -e result ]] || fail 'the output directory appeared during staging'

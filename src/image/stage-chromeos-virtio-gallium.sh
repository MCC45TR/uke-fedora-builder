#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'ChromeOS Gallium capsule: %s\n' "$*" >&2; exit 1; }

[[ ( $# == 3 || $# == 4 ) && -f $1 && -f $2 && ! -e $3 && ! -L $3 ]] ||
    fail "usage: ${0##*/} VERIFIED_ROOT_A CHECKED_AARCH64_GALLIUM NEW_OUTPUT_DIR [CHECKED_AARCH64_MINIGBM]"
root_image=$(realpath -e -- "$1")
candidate=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
library=/usr/lib64/libgallium_dri.so
egl=/usr/lib64/libEGL.so.1.0.0
bytes=$(stat -c %s "$candidate")
(( bytes > 0 && bytes <= 67108864 )) || fail 'invalid library size'
minigbm=''
minigbm_bytes=0
if [[ $# == 4 ]]; then
    minigbm=$(realpath -e -- "$4")
    [[ -f $minigbm ]] || fail 'expected a minigbm library file'
    minigbm_bytes=$(stat -c %s "$minigbm")
    (( minigbm_bytes > 0 && minigbm_bytes <= 2097152 )) || fail 'invalid minigbm library size'
fi
available=$(df -B1 --output=avail -- "${output%/*}" | tail -n1)
(( available >= 4 * (bytes + minigbm_bytes) + 268435456 )) || fail 'insufficient staging space'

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
checksums=(gallium.ext4 original-gallium.sha256 candidate-gallium.sha256 egl.required-symbols)
minigbm_file=libminigbm.so.1.0.0
if [[ -n $minigbm ]]; then
    debugfs -R "dump /usr/lib64/$minigbm_file original-minigbm.so" "$root_image" >> reference.log 2>&1
    debugfs -R "ea_get -f minigbm.context /usr/lib64/$minigbm_file security.selinux" "$root_image" >> reference.log 2>&1
    [[ -s original-minigbm.so && -s minigbm.context ]] || fail 'incomplete original minigbm files'
    readelf -h "$minigbm" > minigbm.header
    grep -Eq 'Machine:[[:space:]]+AArch64$' minigbm.header || fail 'expected an AArch64 minigbm library'
    readelf -d "$minigbm" > minigbm.dynamic
    grep -Eq '\(SONAME\).*\[libgbm\.so\.1\]$' minigbm.dynamic || fail 'expected the ChromeOS GBM SONAME'
    exports original-minigbm.so | grep -E '^(gbm_|minigbm_)' > result/gbm.required-symbols
    exports "$minigbm" | grep -E '^(gbm_|minigbm_)' > minigbm.exports
    cmp result/gbm.required-symbols minigbm.exports || fail 'the minigbm ABI differs from ROOT-A'
    install -m644 "$minigbm" "data/$minigbm_file"
    checksums+=(original-minigbm.sha256 candidate-minigbm.sha256 gbm.required-symbols)
fi
blocks=$(( (bytes + minigbm_bytes + 4095) / 4096 + 4096 ))
mke2fs -q -F -t ext4 -b 4096 -d data result/gallium.ext4 "$blocks"
debugfs -w -R 'ea_set -f context /libgallium_dri.so security.selinux' result/gallium.ext4 > capsule.log 2>&1
debugfs -R 'ea_get -f captured-context /libgallium_dri.so security.selinux' result/gallium.ext4 >> capsule.log 2>&1
cmp context captured-context || fail 'the SELinux label differs from ROOT-A'
debugfs -R 'dump /libgallium_dri.so captured.so' result/gallium.ext4 >> capsule.log 2>&1
cmp "$candidate" captured.so || fail 'readback of the Gallium library differs'
if [[ -n $minigbm ]]; then
    debugfs -w -R "ea_set -f minigbm.context /$minigbm_file security.selinux" result/gallium.ext4 >> capsule.log 2>&1
    debugfs -R "ea_get -f captured-minigbm.context /$minigbm_file security.selinux" result/gallium.ext4 >> capsule.log 2>&1
    cmp minigbm.context captured-minigbm.context || fail 'the minigbm SELinux label differs from ROOT-A'
    debugfs -R "dump /$minigbm_file captured-minigbm.so" result/gallium.ext4 >> capsule.log 2>&1
    cmp "$minigbm" captured-minigbm.so || fail 'readback of the minigbm library differs'
    sha256sum original-minigbm.so | cut -d ' ' -f1 > result/original-minigbm.sha256
    sha256sum captured-minigbm.so | cut -d ' ' -f1 > result/candidate-minigbm.sha256
fi
e2fsck -fn result/gallium.ext4
printf '%s\n' "$(sha256sum original.so | cut -d ' ' -f1)" > result/original-gallium.sha256
printf '%s\n' "$(sha256sum captured.so | cut -d ' ' -f1)" > result/candidate-gallium.sha256
(cd result && sha256sum "${checksums[@]}" > SHA256SUMS)
mv -nT -- result "$output"
[[ ! -e result ]] || fail 'the output directory appeared during staging'

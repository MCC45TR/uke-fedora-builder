#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
umask 077

if (( $# < 1 || $# > 2 )); then
    printf 'Usage: %s OUTPUT_DIRECTORY [FEDORA_42_SIGNING_KEY]\n' "${0##*/}" >&2
    exit 2
fi

output=$(realpath -e -- "$1")
key=${2:-/usr/share/pki/rpm-gpg/RPM-GPG-KEY-fedora-42-primary}
fingerprint=b0f4950458f69e1150c6c5edc8ac4916105ef944
archive=fedora-42-aarch64-gallium-sysroot.tar.xz
base=https://dl.fedoraproject.org/pub/archive/fedora/linux/releases/42/Everything/aarch64/os/Packages

work=$(mktemp -d -- "$output/.gallium-sysroot.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -- "$work/trust" "$work/f42-rpms"

gpg --batch --show-keys --with-colons "$key" > "$work/key"
actual=$(awk -F : '$1 == "fpr" && !seen++ { print tolower($10) }' "$work/key")
if [[ $actual != "$fingerprint" ]]; then
    printf 'Unexpected Fedora 42 signing key fingerprint\n' >&2
    exit 1
fi
rpmkeys --dbpath "$work/trust" --import "$key"

while read -r package; do
    rpm="$work/f42-rpms/$package"
    curl -qfsSL --proto '=https' --max-time 60 --max-filesize 16000000 --retry 2 \
        "$base/${package:0:1}/$package" -o "$rpm"
    rpmkeys --dbpath "$work/trust" --checksig --verbose "$rpm" > "$work/signature"
    grep -Fq "key fingerprint: $fingerprint: OK" "$work/signature"
    grep -Eq 'Payload SHA.*: OK' "$work/signature"
    [[ $(rpm -qp --dbpath "$work/trust" --qf '%{ARCH}' "$rpm") == aarch64 ]]
done <<'PACKAGES'
expat-2.7.1-1.fc42.aarch64.rpm
expat-devel-2.7.1-1.fc42.aarch64.rpm
glibc-2.41-1.fc42.aarch64.rpm
glibc-devel-2.41-1.fc42.aarch64.rpm
kernel-headers-6.14.0-63.fc42.aarch64.rpm
libcxx-20.1.1-1.fc42.aarch64.rpm
libcxx-devel-20.1.1-1.fc42.aarch64.rpm
libcxxabi-20.1.1-1.fc42.aarch64.rpm
libcxxabi-devel-20.1.1-1.fc42.aarch64.rpm
libdrm-2.4.124-2.fc42.aarch64.rpm
libdrm-devel-2.4.124-2.fc42.aarch64.rpm
libgcc-15.0.1-0.11.fc42.aarch64.rpm
zlib-ng-compat-2.2.4-3.fc42.aarch64.rpm
zlib-ng-compat-devel-2.2.4-3.fc42.aarch64.rpm
PACKAGES

(cd "$work/f42-rpms" && sha256sum ./*.rpm > SHA256SUMS)
env -u XZ_OPT -u XZ_DEFAULTS tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
    -C "$work" -cJf "$work/$archive" f42-rpms
ln -T -- "$work/$archive" "$output/$archive"
sha256sum -- "$output/$archive"

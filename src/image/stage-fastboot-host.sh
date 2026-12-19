#!/usr/bin/env bash
# Extract the signed x86_64 PC tool without installing it in the image worker.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 1 && -d $1 ]]
output=$(realpath "$1")
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
cd "$work"
base=https://download.copr.fedorainfracloud.org/results/mcc45tr/uke-host-tools
rpm=uke-fastboot-host-37.0.0p1-3.fc46.x86_64.rpm
fetch=(curl --proto '=https' -fsSL --retry 3 --max-time 60 --max-filesize 2097152)
"${fetch[@]}" "$base/pubkey.gpg" -o project.gpg
"${fetch[@]}" "$base/fedora-rawhide-x86_64/11331168-uke-fastboot-host/$rpm" -o "$rpm"
sha256sum -c --strict <<SUMS
24e3e5ec634e159557dda7b8a68cb11ca3652ec393b1ac68112c7f0629a9dccb  project.gpg
7e6e81605f2a547558d9c463fc3496a3ebef4af9aafcd22d6676bab004b398cb  $rpm
SUMS
mkdir trust
rpmkeys --dbpath "$work/trust" --import project.gpg
rpmkeys --dbpath "$work/trust" --checksig --verbose "$rpm" > signature
grep -Fq 'key fingerprint: b55f43731bed8df0550f0c5d91d58c536b12758f: OK' signature
grep -Fq 'Payload SHA256 digest: OK' signature
client=./usr/libexec/uke-fastboot-host/fastboot
notices=./usr/share/licenses/uke-fastboot-host/original-notices.tar.xz
rpm2cpio "$rpm" | cpio -idm --quiet --no-absolute-filenames "$client" "$notices"
install -m 0755 "$client" "$output/uke-fastboot-linux-x86_64"
install -m 0644 "$notices" "$output/uke-fastboot-linux-x86_64-notices.tar.xz"

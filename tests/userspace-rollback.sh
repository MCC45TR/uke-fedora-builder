#!/usr/bin/env bash
# Exercise the rollback tool with two existing signed, dependency-free RPMs.
set -euo pipefail
export LC_ALL=C
[[ $# -ge 3 ]] || { echo "Usage: $0 OLDER_RPM NEWER_RPM TRUSTED_KEY [TRUSTED_KEY...]" >&2; exit 64; }
older=$(realpath -e -- "$1")
newer=$(realpath -e -- "$2")
shift 2
tool=$(realpath "$(dirname "$0")/../scripts/userspace-rollback.sh")
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture"/{approved,current}/usr/lib/sysimage/rpm "$fixture"/{repos,packages}
for root in approved current; do
    for key; do rpmkeys --root "$fixture/$root" --import "$key"; done
done
prepare() {
    unshare -Ur -- dnf5 -C --no-plugins --setopt=reposdir="$fixture/repos" \
        --installroot="$fixture/$1" --releasever=rawhide --forcearch=aarch64 \
        --setopt=localpkg_gpgcheck=1 --setopt=install_weak_deps=0 -y install "$2"
}
prepare approved "$older" > "$fixture/prepare-approved.log" 2>&1
prepare current "$newer" > "$fixture/prepare-current.log" 2>&1
name=$(rpm --root "$fixture/approved" -qp --qf '%{NAME}' "$older")
expected=$(rpm --root "$fixture/approved" -qp --qf '%{NEVRA}' "$older")
current=$(rpm --root "$fixture/current" -qp --qf '%{NEVRA}' "$newer")
[[ $expected != "$current" && $(rpm --root "$fixture/current" -q --qf '%{NAME}' "$name") == "$name" ]]
sha256sum "$fixture"/{approved,current}/usr/lib/sysimage/rpm/rpmdb.sqlite > "$fixture/rpmdb.before"
cp --reflink=auto "$older" "$fixture/packages/"
digest=$("$tool" capture "$fixture/approved" aarch64 "$fixture/packages" "$fixture/bundle" 8388608 "$name")
preview() { unshare -Ur -- "$tool" preview "$fixture/current" "$fixture/bundle" "$1"; }
preview "$digest" > "$fixture/preview.log" 2>&1
grep -Fq 'Downgrading:' "$fixture/preview.log"
grep -Fq 'Test mode enabled:' "$fixture/preview.log"
[[ $(rpm --root "$fixture/current" -q --qf '%{NEVRA}' "$name") == "$current" ]]
refuse() {
    if "$@" > "$fixture/refused.log" 2>&1; then
        printf 'Unexpected success for %s\n' "$*" >&2
        exit 1
    fi
}
refuse "$tool" capture "$fixture/approved" aarch64 "$fixture/packages" "$fixture/over-limit" 1 "$name"
[[ ! -e $fixture/over-limit ]]
refuse preview "${digest//[0-9a-f]/0}"
payload=("$fixture/bundle/"*.rpm)
[[ ${#payload[@]} == 1 ]]
printf changed >> "${payload[0]}"
refuse preview "$digest"
rm -- "$fixture/packages/"*.rpm
refuse "$tool" capture "$fixture/approved" aarch64 "$fixture/packages" "$fixture/missing" 8388608 "$name"
[[ ! -e $fixture/missing ]]
sha256sum --check --strict "$fixture/rpmdb.before"
printf 'Passed signed downgrade rehearsal, package identity, unchanged snapshots, digest refusal, payload corruption, missing package and storage budget.\n'

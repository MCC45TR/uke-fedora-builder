#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare the December GMS system partition before linking the common kernel.
# No private key is needed. The final AVB signer must verify the rebuilt image,
# regenerate this child, and compare its digest to the signed kernel manifest.
set -Eeuo pipefail
export LC_ALL=C
umask 077
if [[ $# != 7 ]]; then
    printf 'Usage: %s STOCK_SYSTEM STOCK_CHILD INIT_RPM TRUST_DB RPM_SHA256 VERITYSETUP NEW_DIR\n' "${0##*/}" >&2
    exit 64
fi
here=$(cd -- "$(dirname -- "$0")" && pwd)
lock=$here/uke-2.9-20261208-gms/system.json
[[ ! -e $7 && ! -L $7 && $5 =~ ^[0-9a-f]{64}$ ]]
for input in "$1" "$2" "$3"; do [[ -f $input && ! -L $input ]]; done
stock=$(realpath -e -- "$1")
child=$(realpath -e -- "$2")
rpm=$(realpath -e -- "$3")
trust=$(realpath -e -- "$4")
verity=$(realpath -e -- "$6")
output=$(realpath -m -- "$7")
[[ -x $verity && -d $trust && ! -e $output ]]
[[ $(stat -c %s "$stock") == 790134784 && $(stat -c %s "$child") == 4096 ]]
work=$(mktemp -d -- "$output.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd "$work"
digest() { sha256sum < "$1" | cut -d ' ' -f1; }
# Require the COPR signing key, header identity, expected file set, source
# manifest, notice and matching payload before editing an image.
bash "$here/admit-uke-init-rpm.sh" "$rpm" "$trust" admitted "$5"
cp --reflink=auto -- "$stock" system.img
cp -- "$child" reference.img
chmod 0600 system.img
jq -e --arg stock "$(digest system.img)" --arg child "$(digest reference.img)" '
    .profile_id=="axionos-2.9-20261208-gms-uke" and
    .stock_system.image_sha256==$stock and .stock_system.child_sha256==$child
' "$lock" >/dev/null
bash "$here/stage-uke-system-init.sh" --december-gms system.img admitted staged
cp -- staged/system/system/bin/init init
source "$here/replace-uke-system-init.sh"
replace_uke_system_init "$(jq -er .filesystem_epoch "$lock")"
source "$here/refresh-uke-axion-verity.sh"
refresh_verity "$work/system.img" system
root=$(<system.digest)
[[ $root =~ ^[0-9a-f]{64}$ && $root != "$(jq -er .stock_system.verity_root "$lock")" ]]
avbtool info_image --image system.img > updated
# Preserve the footer, algorithm, ranges, properties and salt. Only the
# verity root is expected to differ in the decoded descriptor.
old=$(jq -er .stock_system.verity_root "$lock")
grep -Eq "^ +Root Digest: +$old$" descriptor
sed "s/$old/$root/" descriptor | cmp - updated
mkdir result
jq -n --slurpfile p "$lock" --slurpfile rpm admitted/rpm-provenance.json \
    --arg digest "$(digest system.img)" --arg root "$root" --arg init "$(digest extracted)" '
    $p[0] as $profile | $rpm[0] as $package |
    if ($package.init_sha256!=$init or $package.platform_manifest_sha256!=$profile.platform_manifest_sha256)
    then error("init receipt changed") else
    {schema_version:1,stage:"prelink",profile_id:$profile.profile_id,
     fastboot_sha256:$profile.fastboot_sha256,reference_vbmeta_system_sha256:$profile.stock_system.child_sha256,
     init_rpm:$package,images:{"system.img":{sha256:$digest,verity_root_digest:$root}}}
    end
' > result/system-prelink.json
mv -- system.img result/
mv -T --no-clobber -- result "$output"
[[ ! -e result ]]

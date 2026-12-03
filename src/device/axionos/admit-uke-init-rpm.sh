#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Admit the signed AxionOS init image-builder input without installing it.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 3 || $# == 4 ]] || {
    printf 'Usage: %s INIT_RPM COPR_TRUST_DB NEW_OUTPUT [EXPECTED_RPM_SHA256]\n' "${0##*/}" >&2
    exit 64
}
[[ -f $1 && ! -L $1 && -d $2 && ! -e $3 && ! -L $3 ]]
if [[ $# == 4 ]]; then [[ $4 =~ ^[0-9a-f]{64}$ ]]; fi
source_rpm=$(realpath -e -- "$1")
trust=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
key=2204a661ea630a5303500085538797e72a3e4eca
nevra=uke-axion-init-1.0.0-1.fc46.aarch64
work=$(mktemp -d -- "${output%/*}/.axion-init-rpm.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
rpm=$work/input.rpm
result=$work/result
mkdir -- "$result"
cp --reflink=auto -- "$source_rpm" "$rpm"
rpm_sha256=$(sha256sum < "$rpm")
rpm_sha256=${rpm_sha256%% *}
if [[ $# == 4 && $4 != "$rpm_sha256" ]]; then
    printf 'AxionOS init RPM digest mismatch\n' >&2
    exit 1
fi
rpmkeys --dbpath "$trust" -Kv "$rpm" > "$work/signatures"
grep -Eq "^[[:space:]]+Header OpenPGP .+ signature, key fingerprint: $key: OK$" "$work/signatures"
grep -Eq "^[[:space:]]+Legacy OpenPGP .+ signature, key fingerprint: $key: OK$" "$work/signatures"
if grep -Eq 'NOKEY|BAD|NOT OK' "$work/signatures"; then exit 1; fi
package_identity=$(rpm --dbpath "$trust" -qp --qf '%{EPOCHNUM} %{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$rpm")
if [[ $package_identity != "0 $nevra" ]]; then
    printf 'AxionOS init RPM identity mismatch. Expected %s, found %s\n' "0 $nevra" "$package_identity" >&2
    exit 1
fi

package_dir=/usr/share/uke-axion-init
license_dir=/usr/share/licenses/uke-axion-init
rpm --dbpath "$trust" -qp --qf '%{FILEDIGESTALGO}\n[%{FILENAMES}\t%{FILEMODES:perms}\t%{FILESIZES}\t%{FILEDIGESTS}\n]' \
    "$rpm" > "$work/headers"
{
    read -r algorithm
    [[ $algorithm == 8 ]]
    declare -A seen=()
    count=0
    while IFS=$'\t' read -r path mode bytes digest; do
        case $path in
            "$package_dir"|"$license_dir") expected=drwxr-xr-x ;;
            "$package_dir/init") expected=-rwxr-xr-x ;;
            "$package_dir/init-build.json"|"$package_dir/resolved-manifest.xml"|"$package_dir/SHA256SUMS"|\
            "$license_dir/LICENSE"|"$license_dir/NOTICE") expected=-rw-r--r-- ;;
            *) exit 1 ;;
        esac
        [[ ! -v seen[$path] && $mode == "$expected" ]]
        seen[$path]=1
        if [[ $mode == d* ]]; then continue; fi
        [[ $bytes =~ ^[1-9][0-9]*$ && $digest =~ ^[0-9a-f]{64}$ ]]
        file=$result/${path##*/}
        # Extract data only. Archive member paths and permissions never create files.
        rpm2cpio "$rpm" | cpio --extract --to-stdout --quiet ".$path" > "$file"
        [[ $(stat -c %s -- "$file") == "$bytes" ]]
        printf '%s  %s\n' "$digest" "$file" | sha256sum --check --strict --quiet
        count=$((count + 1))
    done
    [[ $count == 6 ]]
} < "$work/headers"
(cd -- "$result"; sha256sum init init-build.json resolved-manifest.xml) | cmp -- "$result/SHA256SUMS" -
cmp -- "$profile/init-platform-lock.xml" "$result/resolved-manifest.xml"
init_sha256=$(sha256sum < "$result/init")
manifest_sha256=$(sha256sum < "$result/resolved-manifest.xml")
notice_sha256=$(sha256sum < "$result/NOTICE")
native_sha256=$(sha256sum < "$profile/init-native-host-lock.json")
jq -se --slurpfile source "$profile/init-source.json" --arg init "${init_sha256%% *}" \
    --arg manifest "${manifest_sha256%% *}" --arg notice "${notice_sha256%% *}" --arg native "${native_sha256%% *}" '
    length == 1 and (.[0] |
        .schema_version == 1 and .target == "init_second_stage" and .spoof_safetynet == false and
        .build_product == {product:"aosp_arm64",release:"bp4a",variant:"user"} and .source == $source[0] and
        .init_sha256 == $init and .source.platform_manifest_sha256 == $manifest and
        .resolved_manifest_sha256 == $manifest and .notice_sha256 == $notice and .native_host.lock_sha256 == $native)
' "$result/init-build.json" > /dev/null
chmod 0755 "$result/init"
jq -n --arg nevra "$nevra" --arg rpm_sha256 "$rpm_sha256" --arg signing_key_fingerprint "$key" \
    --arg init_sha256 "${init_sha256%% *}" --arg platform_manifest_sha256 "${manifest_sha256%% *}" \
    '{schema_version:1, $nevra, $rpm_sha256, $signing_key_fingerprint,
      $init_sha256, $platform_manifest_sha256}' > "$result/rpm-provenance.json"
mv -T --no-clobber -- "$result" "$output"
[[ ! -e $result ]]

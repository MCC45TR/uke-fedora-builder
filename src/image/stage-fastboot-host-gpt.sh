#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Extract PC clients from the requested signed COPR build.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 2 && $1 =~ ^[1-9][0-9]{0,10}$ && ! -e $2 && ! -L $2 ]]
id=$1 output=$2
tree=$(cd -- "$(dirname -- "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
api=https://copr.fedorainfracloud.org/api_3
repository=https://download.copr.fedorainfracloud.org/results/mcc45tr/uke-linux-unstable
fetch=(curl -qfsSL --proto '=https' --retry 3 --max-time 90 --max-filesize 45000000)
"${fetch[@]}" "$api/build/$id" > "$work/build.json"
evr=$(jq -er --argjson id "$id" '
    select(.id==$id and .ownername=="mcc45tr" and .projectname=="uke-linux-unstable" and .state=="succeeded" and
        .source_package.name=="uke-host-gpt") | .source_package.version | select(test("^[0-9]+[.][0-9]+[.][0-9]+-1$"))
' "$work/build.json")
"${fetch[@]}" "$api/build-chroot/list?build_id=$id" > "$work/chroots.json"
"${fetch[@]}" "$repository/pubkey.gpg" > "$work/key.asc"
pin=$(jq -er .channels.unstable.fingerprint "$tree/configs/public-build.json")
[[ $(gpg --batch --show-keys --with-colons "$work/key.asc" | awk -F: '$1=="fpr" && !seen++ {print $10}') == "$pin" ]]
mkdir "$work/keys" "$output"
rpmkeys --dbpath "$work/keys" --import "$work/key.asc"

record_client() {
    local arch=$1 package=$2 member machine
    member=uke-recoveryctl-linux-$arch
    readelf -lW "$output/$member" > "$work/headers"
    readelf -dW "$output/$member" > "$work/dynamic"
    if grep -Eq 'INTERP|NEEDED' "$work/headers" "$work/dynamic"; then exit 1; fi
    machine=$(od --endian=little -An -tu2 -j18 -N2 "$output/$member" | tr -d ' ')
    [[ ($arch == x86_64 && $machine == 62) || ($arch == aarch64 && $machine == 183) ]]
    chmod 755 "$output/$member"
    rpm2cpio "$package" | cpio -i --quiet --to-stdout './usr/share/licenses/uke-host-gpt/*' > "$output/uke-host-gpt-$arch-LICENSES.txt"
    [[ -s $output/uke-host-gpt-$arch-LICENSES.txt ]]
    jq -nc --arg arch "$arch" --arg file "$member" --arg evr "$evr" --arg id "$id" \
        --arg hash "$(sha256sum < "$output/$member" | cut -d ' ' -f 1)" --argjson bytes "$(stat -c %s "$output/$member")" '
        {key:$arch,value:{member:$file,sha256:$hash,bytes:$bytes,version:($evr|split("-")[0]),copr_build:($id|tonumber)}}
    '
}

for arch in x86_64 aarch64; do
    chroot=fedora-rawhide-$arch
    result="$repository/$chroot/$id-uke-host-gpt/"
    if ! jq -e --arg chroot "$chroot" --arg result "$result" '
        [.items[] | select(.name==$chroot and .state=="succeeded" and .result_url==$result)] | length==1
    ' "$work/chroots.json" >/dev/null; then continue; fi
    name=uke-host-gpt-$evr.fc46.$arch
    package=$work/$name.rpm
    "${fetch[@]}" "$result$name.rpm" > "$package"
    rpmkeys --dbpath "$work/keys" --checksig "$package" | grep -F 'signatures OK' >&2
    [[ $(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$package") == "$name" ]]
    member=uke-recoveryctl-linux-$arch
    rpm2cpio "$package" | cpio -i --quiet --to-stdout ./usr/libexec/uke-host-gpt/uke-recoveryctl > "$output/$member"
    record_client "$arch" "$package"
    if [[ $arch == aarch64 && ! -e $output/uke-recoveryctl-linux-x86_64 ]]; then
        cross=uke-recoveryctl-linux-x86_64
        cross_archive=/usr/share/uke-host-gpt/$cross.tar.gz
        rpm -qpl "$package" > "$work/rpm-files"
        if grep -Fxq "$cross_archive" "$work/rpm-files"; then
            rpm2cpio "$package" | cpio -i --quiet --to-stdout ".$cross_archive" > "$work/cross.tar.gz"
            [[ $(tar -tzf "$work/cross.tar.gz") == "$cross" ]]
            tar -xOzf "$work/cross.tar.gz" "$cross" > "$output/$cross"
            record_client x86_64 "$package"
        fi
    fi
done > "$work/clients.jsonl"
jq -es 'select(length>0) | from_entries' "$work/clients.jsonl" > "$output/host-gpt-clients.json"

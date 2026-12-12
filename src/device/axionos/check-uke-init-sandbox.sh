#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Check the native Soong sandbox before acquiring the Android platform tree.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 0 && $(uname -s) == Linux && $(uname -m) == aarch64 ]] || {
    printf 'The AxionOS sandbox check requires a Linux ARM64 build worker\n' >&2
    exit 64
}
here=$(cd -- "$(dirname -- "$0")" && pwd)
lock=$here/uke-2.9-20261123/init-native-host-lock.json
work=$(mktemp -d "$PWD/.axion-sandbox.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/bin" "$work/lib64" "$work/src" "$work/out"

toolchain=$(jq -ec '
    .locked_platform_toolchains[] | select(.id == "build-tools-r4-arm64" and
        .git_url == "https://android.googlesource.com/platform/prebuilts/build-tools" and
        .source_path == "linux-arm64" and (.commit | test("^[0-9a-f]{40}$")))
' "$lock")
revision=$(jq -er '.commit' <<< "$toolchain")
url=https://android.googlesource.com/platform/prebuilts/build-tools/+/$revision/linux-arm64
for path in bin/nsjail lib64/{libc++,libc_musl,libnl,libprotobuf-cpp-full,libz-host}.so; do
    hash=$(jq -er --arg path "$path" '
        [.objects[] | select(.path == $path) | .sha256] |
        select(length == 1) | .[0] | select(test("^[0-9a-f]{64}$"))
    ' <<< "$toolchain")
    curl -q --fail --silent --show-error --proto '=https' --retry 2 --max-time 45 \
        --max-filesize 12000000 "$url/$path?format=TEXT" | base64 -d > "$work/$path"
    printf '%s  %s\n' "$hash" "$work/$path" | sha256sum --check --strict --quiet
done
chmod 0700 "$work/bin/nsjail"
group=nogroup
getent group "$group" >/dev/null || group=nobody
proc_mount=()
outer_kcore=
if [[ ${UKE_SOONG_COPR_PROC:-0} == 1 ]]; then
    proc_mount=(--disable_proc -R /proc)
    outer_kcore=$(stat -Lc '%d:%i:%F:%t:%T' /proc/kcore 2>/dev/null || printf 'missing')
fi
cd -- "$work/src"
if ! timeout --kill-after=5s 30s "$work/bin/nsjail" \
    -H android-build -e -u nobody -g "$group" -R / "${proc_mount[@]}" \
    -B /tmp -B "$work/src" -B "$work/out" --disable_clone_newcgroup \
    -- /bin/bash -ec '
        [[ $(hostname) == android-build ]]
        findmnt -rn -M /proc -o TARGET,VFS-OPTIONS | grep -Eq "^/proc ro(,|$)"
        if [[ -n $1 ]]; then
            [[ $(stat -Lc "%d:%i:%F:%t:%T" /proc/kcore 2>/dev/null || printf missing) == "$1" ]]
        fi
    ' _ "$outer_kcore"; then
    printf 'The COPR worker could not run the native AxionOS Soong sandbox\n' >&2
    exit 1
fi
printf 'The native AxionOS Soong sandbox probe passed\n'

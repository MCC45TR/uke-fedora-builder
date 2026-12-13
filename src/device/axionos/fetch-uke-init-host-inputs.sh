#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Acquire the pinned native tool inputs before the offline AxionOS init build.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 1 && ! -e $1 && ! -L $1 ]] || {
    printf 'Usage: %s NEW_INPUT_DIRECTORY\n' "${0##*/}" >&2
    exit 64
}
output=$(realpath -m -- "$1")
[[ -d ${output%/*} ]]
read -r block available < <(stat -f -c '%S %a' "${output%/*}")
((block * available > 12 * 1024 * 1024 * 1024)) || {
    printf 'Insufficient filesystem space for the native AxionOS tools\n' >&2
    exit 1
}
here=$(cd -- "$(dirname -- "$0")" && pwd)
lock=$here/uke-2.9-20261123/init-native-host-lock.json
work=$(mktemp -d -- "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
result=$work/result
mkdir -p -- "$result/repos" "$result/java"

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
    GIT_NAMESPACE GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
fetch_git() (
    local repository=$1 url=$2 revision=$3
    shift 3
    ulimit -f 2097152
    timeout 300s git -C "$repository" -c http.version=HTTP/1.1 -c http.lowSpeedLimit=2000 -c http.lowSpeedTime=80 \
        fetch --quiet --no-tags --no-write-fetch-head "$@" "$url" "$revision"
)
jq -c '.supplemental_toolchains[]' "$lock" > "$work/toolchains"
while IFS= read -r tool; do
    id=$(jq -er '.id' <<< "$tool")
    url=$(jq -er '.git_url' <<< "$tool")
    commit=$(jq -er '.commit' <<< "$tool")
    source_path=$(jq -er '.source_path' <<< "$tool")
    tree=$(jq -er '.tree_oid' <<< "$tool")
    [[ $url == https://android.googlesource.com/platform/prebuilts/* ]]
    repository=$result/repos/$id
    git init --bare --quiet "$repository"
    if [[ $source_path == . ]]; then
        fetch_git "$repository" "$url" "$commit" --depth=1
        [[ $(git -C "$repository" rev-parse "$commit^{tree}") == "$tree" ]]
    else
        fetch_git "$repository" "$url" "$commit" --depth=1 --filter=blob:none
        [[ $(git -C "$repository" rev-parse "$commit:$source_path") == "$tree" ]]
        # Ask a separate object store for just this tree and its contents.
        # This leaves the neighboring compiler or Rust versions unfetched.
        subtree=$work/$id-subtree.git
        git init --bare --quiet "$subtree"
        fetch_git "$subtree" "$url" "$tree"
        cp -a --reflink=auto -- "$subtree/objects/." "$repository/objects/"
    fi
    git -C "$repository" ls-tree -r --format='%(objectname)' "$tree" |
        GIT_ALLOW_PROTOCOL= GIT_NO_LAZY_FETCH=1 git -C "$repository" cat-file --batch-check |
        awk 'NF != 3 || $2 != "blob" || $3 !~ /^[0-9]+$/ {bad=1} END {exit(bad || !NR)}'
done < "$work/toolchains"

fetch_java() {
    local url=$1 name=$2 limit=$3 hash=$4
    curl -q --fail --silent --show-error --location --proto '=https' --max-time 180 \
        --max-filesize "$limit" --speed-time 30 --speed-limit 1000 "$url" -o "$result/java/$name"
    printf '%s  %s\n' "$hash" "$result/java/$name" | sha256sum --check --strict --quiet
}
java=$(jq -ec '.worker_java' "$lock")
asset=$(jq -er '.asset_name' <<< "$java")
fetch_java "$(jq -er '.download_url' <<< "$java")" "$asset" \
    "$(jq -er '.compressed_bytes' <<< "$java")" "$(jq -er '.sha256' <<< "$java")"
fetch_java "$(jq -er '.detached_signature_url' <<< "$java")" "$asset.sig" \
    65536 "$(jq -er '.detached_signature_sha256' <<< "$java")"
fetch_java "$(jq -er '.signing_key_url' <<< "$java")" adoptium-signing-key.asc \
    65536 "$(jq -er '.signing_key_sha256' <<< "$java")"
mv -T --no-clobber -- "$result" "$output"
[[ ! -e $result ]]

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Acquire the locked AxionOS platform for the native ARM64 init build.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'AxionOS platform acquisition: %s\n' "$*" >&2; exit 1; }
[[ $# == 5 || ( $# == 6 && $6 == --metadata-only ) ]] || {
    printf 'Usage: %s REPO_LAUNCHER NEW_CHECKOUT RESERVE_BYTES RESERVE_INODES MAX_SECONDS [--metadata-only]\n' "${0##*/}" >&2
    exit 64
}
[[ -f $1 && ! -L $1 && ! -e $2 && ! -L $2 && $3 =~ ^[1-9][0-9]{0,14}$ &&
   $4 =~ ^[1-9][0-9]{0,11}$ && $5 =~ ^[1-9][0-9]{0,6}$ ]] || fail 'invalid launcher, new checkout or resource budget'
launcher=$(realpath -e -- "$1")
checkout=$(realpath -m -- "$2")
parent=${checkout%/*}
reserve_bytes=$3
reserve_inodes=$4
deadline=$((SECONDS + $5))
[[ $checkout != / && -d $parent ]] || fail 'the checkout parent must exist'

available() {
    local filesystem block blocks inode_capacity inodes
    read -r filesystem block blocks inode_capacity inodes < <(stat -f -c '%T %S %a %c %d' -- "$1") || return 1
    [[ $block =~ ^[1-9][0-9]*$ && $blocks =~ ^[0-9]+$ && $inode_capacity =~ ^[0-9]+$ &&
       $inodes =~ ^[0-9]+$ ]] || return 1
    if ((blocks < (reserve_bytes + block - 1) / block)); then
        printf 'Free bytes on %s: %s. Required reserve: %s.\n' "$filesystem" "$((block * blocks))" "$reserve_bytes" >&2
        return 1
    fi
    # Btrfs allocates inodes dynamically. Tmpfs reports zero totals when
    # mounted with nr_inodes=0, as on Fedora Copr build workers.
    if [[ ( $filesystem == btrfs || $filesystem == tmpfs ) && $inode_capacity == 0 && $inodes == 0 ]]; then
        return 0
    fi
    if ((inodes < reserve_inodes)); then
        printf 'Free inodes on %s: %s. Required reserve: %s.\n' "$filesystem" "$inodes" "$reserve_inodes" >&2
        return 1
    fi
}
available "$parent" || fail 'insufficient free space or inodes for the requested build reserve'

here=$(cd -- "$(dirname -- "$0")" && pwd)
lock=$here/uke-2.9-20261123/init-platform-lock.xml
lock_sha256=$(jq -er '.platform_manifest_sha256 | select(test("^[a-f0-9]{64}$"))' \
    "$here/uke-2.9-20261123/init-source.json")
launcher_sha256=1211b57b57e4122a9c546295a59b37d24068f1164d0e87bef096d5323c413e4f
repo_url=https://gerrit.googlesource.com/git-repo
repo_commit=d27d6829a84f488b7253ea693dcc429076c33914
manifest_url=https://github.com/AxionAOSP/android.git
manifest_commit=6c9511920c8ca6202f4354c6eb9af1ee73ad9184
[[ -f $lock && ! -L $lock ]]
printf '%s  %s\n' "$launcher_sha256" "$launcher" "$lock_sha256" "$lock" | sha256sum -c --strict --quiet ||
    fail 'Repo launcher or platform lock digest mismatch'
mkdir -- "$checkout"
control=$(mktemp -d -- "$checkout/.uke-acquisition.XXXXXXXX")
install -m700 -- "$launcher" "$control/repo"
install -m600 -- "$lock" "$control/lock.xml"
printf '%s  %s\n' "$launcher_sha256" "$control/repo" "$lock_sha256" "$control/lock.xml" | sha256sum -c --strict --quiet
mkdir -- "$control/tmp"
# Mock may have no per-user runtime socket directory. Keep Repo's
# private GnuPG home short enough for its agent's Unix socket then.
repo_config=$(mktemp -d /tmp/uke-axion-repo.XXXXXXXX)

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
    GIT_NAMESPACE GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_REPLACE_REF_BASE PYTHONPATH PYTHONHOME
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0 \
    GIT_ALLOW_PROTOCOL=https REPO_TRACE=0 REPO_CONFIG_DIR="$repo_config" TMPDIR="$control/tmp"

repo_pid=
stop_repo() {
    if [[ -n $repo_pid ]]; then
        # Signal only the owned timeout supervisor. It forwards TERM and bounds
        # escalation within the Repo command's own process group.
        kill -TERM "$repo_pid" 2>/dev/null || :
        wait "$repo_pid" 2>/dev/null || :
        repo_pid=
    fi
}
cleanup() {
    stop_repo
    if [[ -d $repo_config/.repoconfig/gnupg ]]; then
        gpgconf --homedir "$repo_config/.repoconfig/gnupg" --kill gpg-agent 2>/dev/null || :
    fi
    find "$repo_config" -depth -delete
    find "$control" -depth -delete
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run_repo() {
    local remaining=$((deadline - SECONDS)) status=0
    ((remaining > 0)) || fail 'acquisition time budget expired'
    available "$checkout" || fail 'build reserve reached before starting Repo'
    (
        cd -- "$checkout"
        exec timeout --signal=TERM --kill-after=30s "${remaining}s" "$control/repo" "$@"
    ) </dev/null &
    repo_pid=$!
    while kill -0 "$repo_pid" 2>/dev/null; do
        if ! available "$checkout"; then
            stop_repo
            fail 'build reserve reached. The partial checkout was retained'
        fi
        sleep 2
    done
    wait "$repo_pid" || status=$?
    repo_pid=
    ((status == 0)) || fail "Repo $1 exited with status $status. The partial checkout was retained"
    available "$checkout" || fail 'build reserve reached. The checkout was retained'
}

check_origins() {
    local dir=$checkout/.repo
    [[ $(git -C "$dir/repo" rev-parse --verify 'HEAD^{commit}') == "$repo_commit" &&
       $(git -C "$dir/repo" remote get-url --all origin) == "$repo_url" &&
       $(git -C "$dir/manifests" rev-parse --verify 'HEAD^{commit}') == "$manifest_commit" &&
       $(git --git-dir="$dir/manifests.git" remote get-url --all origin) == "$manifest_url" ]] ||
        fail 'unexpected Repo or AxionOS manifest origin or commit'
}

run_repo init --quiet --no-clone-bundle --depth=1 --manifest-depth=1 \
    --repo-url="$repo_url" --repo-rev=v2.67 -u "$manifest_url" -b "$manifest_commit" \
    --manifest-upstream-branch=refs/heads/lineage-23.2
check_origins
manifest=$checkout/.repo/manifests/init-platform-lock.xml
[[ ! -e $manifest && ! -L $manifest ]]
install -m644 -- "$control/lock.xml" "$manifest"
run_repo init --quiet -m init-platform-lock.xml
check_origins
run_repo manifest -o "$control/rendered.xml"
xmllint --nonet --noblanks --c14n "$control/lock.xml" > "$control/lock.c14n"
xmllint --nonet --noblanks --c14n "$control/rendered.xml" | cmp -s -- "$control/lock.c14n" - ||
    fail 'the selected platform manifest differs from the lock'

if [[ ${6:-} == --metadata-only ]]; then
    printf 'Verified the Repo metadata and selected the locked platform in %s\n' "$checkout"
    exit 0
fi
run_repo sync --current-branch --no-tags --no-clone-bundle --fail-fast --jobs=2 --no-use-superproject --no-manifest-update
check_origins
printf 'Synchronized the locked AxionOS platform in %s\n' "$checkout"

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Keep sparse GPT rehearsal files on Linux when called by the Windows installer.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# -ge 3 ]] || exit 2
here=$(cd -- "$(dirname -- "$0")" && pwd)
if [[ $3 == locate && $# == 5 ]]; then
    if [[ $1 != auto ]]; then
        command -v "$1"
        exit
    fi
    archive=$4 release_sha=$5
    arch=$(uname -m)
    if [[ $arch == x86_64 || $arch == aarch64 ]]; then
        member=uke-recoveryctl-linux-$arch
        listing=$(unzip -Z1 "$archive")
        count=$(grep -Fxc -- "$member" <<< "$listing" || :)
        if ((count>0)); then
            [[ $count == 1 ]]
            [[ $release_sha =~ ^[a-f0-9]{64}$ && $(sha256sum < "$archive" | cut -d ' ' -f 1) == "$release_sha" ]]
            [[ $(grep -Fxc manifest.json <<< "$listing") == 1 ]]
            read -r hash bytes < <(unzip -p "$archive" manifest.json | jq -er --arg arch "$arch" --arg member "$member" '
                .host_gpt_clients[$arch] | select(.member==$member and
                (.sha256|test("^[a-f0-9]{64}$")) and (.bytes | type=="number" and .==floor and .>0 and .<=33554432)) |
                [.sha256,.bytes] | @tsv')
            cache=${UKE_GPT_WORK_DIRECTORY:-${XDG_CACHE_HOME:-$HOME/.cache}/uke-gpt-planner}/tools
            mkdir -p -- "$cache"
            cache=$(realpath -e -- "$cache")
            tool=$cache/$member-$hash
            if [[ ! -e $tool && ! -L $tool ]]; then
                file=$(mktemp -- "$cache/.client.XXXXXXXX")
                trap 'unlink "$file" 2>/dev/null || :' EXIT
                unzip -p "$archive" "$member" | head -c "$((bytes+1))" > "$file"
                [[ $(stat -c %s -- "$file") == "$bytes" && $(sha256sum < "$file" | cut -d ' ' -f 1) == "$hash" ]]
                chmod 500 "$file"
                ln -T -- "$file" "$tool" 2>/dev/null || [[ -f $tool && ! -L $tool ]]
            fi
            [[ -f $tool && ! -L $tool && -x $tool && $(stat -c %s -- "$tool") == "$bytes" &&
               $(sha256sum < "$tool" | cut -d ' ' -f 1) == "$hash" ]]
            printf '%s\n' "$tool"
            exit
        fi
    fi
    command -v uke-recoveryctl || { printf '%s\n' 'The PC GPT tool is required. Set UKE_GPT_TOOL to uke-recoveryctl.' >&2; exit 1; }
    exit
fi
gpt=$(command -v "$1") || { printf 'The PC GPT tool is required. Set UKE_GPT_TOOL to uke-recoveryctl.\n' >&2; exit 1; }
state=$2
if [[ $state != - && $state != bundled ]]; then
    state=$(command -v "$state") || { printf 'Set UKE_BOOT_STATE_TOOL to the PC boot-state-image tool.\n' >&2; exit 1; }
fi
action=$3
shift 3
if [[ $action == check && $# == 0 ]]; then exit; fi

cache=${UKE_GPT_WORK_DIRECTORY:-${XDG_CACHE_HOME:-$HOME/.cache}/uke-gpt-planner}
mkdir -p -- "$cache"
work=$(mktemp -d "$cache/.layout.XXXXXXXX")
published=
trap 'find "$work" -depth -delete; if [[ -n $published ]]; then find "$published" -depth -delete; fi' EXIT
case "$action:$#" in
    capture:2)
        output=$2
        bash "$here/import-gpt-capture.sh" "$gpt" "$1" "$work/result"
        ;;
    bundle:5)
        output=$5
        bash "$here/prepare-fastboot-gpt.sh" "$gpt" "$state" "$1" "$2" "$3" "$4" "$work/result"
        ;;
    *) exit 2 ;;
esac
[[ ! -e $output && ! -L $output && -d $(dirname -- "$output") ]]
published=$(mktemp -d "${output}.XXXXXXXX")
cp -R -T -- "$work/result" "$published"
mv -T --no-clobber -- "$published" "$output"
[[ ! -e $published ]]
published=

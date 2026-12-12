#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Keep sparse GPT rehearsal files on Linux when called by the Windows installer.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# -ge 3 ]] || exit 2
here=$(cd -- "$(dirname -- "$0")" && pwd)
gpt=$(command -v "$1") || { printf 'The PC GPT tool is required. Set UKE_GPT_TOOL to uke-recoveryctl.\n' >&2; exit 1; }
state=$2
if [[ $state != - && $state != bundled ]]; then
    state=$(command -v "$state") || { printf 'Set UKE_BOOT_STATE_TOOL to the PC boot-state-image tool.\n' >&2; exit 1; }
fi
action=$3
shift 3
if [[ $action == check && $# == 0 ]]; then exit; fi

cache=${UKE_GPT_WORK_DIRECTORY:-${XDG_CACHE_HOME:-$HOME/.cache}/uke-gpt-planner}
mkdir -p -m 700 -- "$cache"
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

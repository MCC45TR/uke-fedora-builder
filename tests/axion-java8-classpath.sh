#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
umask 077
[[ $# == 1 ]]
src=$(realpath -e -- "$1")
here=$(cd -- "$(dirname -- "$0")" && pwd)
stage=$here/../src/device/axionos/stage-uke-java8-classpath.sh
tmp=$(mktemp -d)
trap 'find "$tmp" -depth -delete' EXIT
base=$tmp/jdk8
mkdir -p "$base/linux-x86"
in=$base/linux-x86
out=$base/linux-arm64
files=(jre/lib/jce.jar jre/lib/rt.jar lib/tools.jar)
for f in "${files[@]}"; do
    mkdir -p "$in/${f%/*}"
    cp --reflink=auto -- "$src/$f" "$in/$f"
done
mkdir "$in/bin"
touch "$in/bin/java"
bash "$stage" "$base"
for f in "${files[@]}"; do cmp "$out/$f" "$src/$f"; done
[[ ! -e $out/bin && $(find "$out" -type f | wc -l) == 3 ]]
if bash "$stage" "$base"; then exit 1; fi
mv "$out" "$tmp/good"
reject() {
    if bash "$stage" "$base" >"$tmp/log" 2>&1; then exit 1; fi
    [[ ! -e $out ]]
}
for f in "${files[@]}"; do
    mv "$in/$f" "$tmp/source"
    reject
    ln -s "$tmp/source" "$in/$f"
    reject
    unlink "$in/$f"
    printf 'bad input\n' > "$in/$f"
    reject
    mv "$tmp/source" "$in/$f"
done
echo 'Refused preexisting classpath, missing files, links and corrupt inputs'

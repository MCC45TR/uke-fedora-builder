#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the native ARM64 host source changes for the pinned AxionOS init build.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 2 && -d $1 && ! -e $2 && ! -L $2 ]] || {
    printf 'Usage: %s AXION_PLATFORM NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
source_root=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
pins=$profile/init-platform-lock.xml
sources=$profile/init-arm64-host.tsv

for project in build/make build/soong prebuilts/misc prebuilts/rust packages/apps/Etar; do
    commit=$(xmllint --nonet --xpath "string(/manifest/project[@path='$project']/@revision)" "$pins")
    [[ $commit =~ ^[a-f0-9]{40}$ && -d $source_root/$project ]]
    [[ $(git -C "$source_root/$project" rev-parse --show-toplevel) == "$source_root/$project" ]]
    [[ $(git -C "$source_root/$project" rev-parse HEAD) == "$commit" ]] || {
        printf 'Unexpected AxionOS checkout revision for %s\n' "$project" >&2
        exit 1
    }
done

work=$(mktemp -d -- "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
result=$work/result
mkdir -- "$result"
while IFS=$'\t' read -r before after file; do
    [[ $file =~ ^(build/(make|soong)|prebuilts/(misc|rust)|packages/apps/Etar)/([A-Za-z0-9_-]+/)*[A-Za-z0-9_.-]+$ &&
       $after =~ ^[a-f0-9]{64}$ && ( $before =~ ^[a-f0-9]{64}$ || $before == - ) ]]
    mkdir -p -- "$result/${file%/*}"
    if [[ $before == - ]]; then
        [[ ! -e $source_root/$file && ! -L $source_root/$file ]]
    else
        [[ -f $source_root/$file && $(realpath -e -- "$source_root/$file") == "$source_root/$file" ]]
        cp --preserve=mode -- "$source_root/$file" "$result/$file"
        printf '%s  %s\n' "$before" "$result/$file" | sha256sum --check --strict --quiet
    fi
    printf '%s  %s\n' "$after" "$file" >> "$work/expected"
done < "$sources"
patch --batch --forward --fuzz=0 -d "$result" -p1 -i "$profile/init-arm64-host.patch"
(
    cd -- "$result"
    sha256sum --check --strict --quiet "$work/expected"
    find build prebuilts packages -type f -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
    cmp -- "$work/expected" SHA256SUMS
)
mv -T --no-clobber -- "$result" "$output"
[[ ! -e $result ]]

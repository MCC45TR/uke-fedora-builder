#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Select the exact OS4 boot-pair files from a locally staged firmware tree.
set -Eeuo pipefail
export LC_ALL=C
[[ $# == 3 ]] || { echo 'Expected staged firmware, OS4 manifest and output directory' >&2; exit 64; }
tree=$(realpath -e -- "$1")
profile=$(realpath -e -- "$2")
output=$(realpath -e -- "$3")
[[ -d $tree && -d $output ]]
stage=$(mktemp -d -- "$output/.os4.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
while IFS=$'\t' read -r name bytes digest; do
    path=$(realpath -e -- "$tree/$name")
    [[ $path == "$tree/$name" && -f $path && $(stat -c %s -- "$path") == "$bytes" ]]
    install -Dm644 -- "$path" "$stage/files/$name"
    printf '%s  %s\n' "$digest" "$stage/files/$name" | sha256sum --check --status --strict
done < <(jq -er '.runtime_files[]|[.path,.bytes,.sha256]|@tsv' "$profile")
tar_args=(--format=ustar --owner=0 --group=0 --numeric-owner --mtime=@0
          --mode=644 -C "$stage/files" --verbatim-files-from -T -)
jq -er '.files[].path|sub("^usr/lib/firmware/";"")' "$profile" |
    tar -cf "$stage/early-firmware.tar" "${tar_args[@]}"
jq -er '.runtime_files[].path' "$profile" |
    tar -cf "$stage/os4-root-firmware.tar" "${tar_args[@]}"
(cd "$stage"
 jq -er '(.archive_sha256+"  early-firmware.tar"),(.runtime_archive_sha256+"  os4-root-firmware.tar")' "$profile" |
     sha256sum --check --strict -)
for name in early-firmware.tar os4-root-firmware.tar; do
    if [[ -e $output/$name || -L $output/$name ]]; then
        [[ -f $output/$name && ! -L $output/$name ]]
        cmp -- "$stage/$name" "$output/$name"
    else
        mv -T --no-copy --update=none-fail -- "$stage/$name" "$output/$name"
    fi
done

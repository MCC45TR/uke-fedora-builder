#!/usr/bin/env bash
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=../src/public/root-metadata.sh
# shellcheck disable=SC1091
source "$repo/src/public/root-metadata.sh"

root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
bin=$root/usr/bin
mkdir -p "$bin"
contexts=$root/file_contexts
printf '/usr/bin/fish -- system_u:object_r:shell_exec_t:s0\n/usr/bin/.* -- system_u:object_r:bin_t:s0\n' > "$contexts"
public_root_split_fish_labels "$root" "$contexts"
printf 'same Fedora payload\n' > "$bin/fish"
chmod 0751 "$bin/fish"
touch -d '2026-12-02 00:00:00.125 UTC' "$bin/fish"
ln "$bin/fish" "$bin/fish_indent"
ln "$bin/fish" "$bin/fish_key_reader"
ln "$bin/fish" "$bin/unrelated"
metadata=$(stat -c '%u:%g:%a:%y' "$bin/fish")
public_root_split_fish_labels "$root" "$contexts"
for helper in "$bin/fish_indent" "$bin/fish_key_reader"; do
    [[ ! $helper -ef $bin/fish ]]
    [[ $(stat -c '%u:%g:%a:%y' "$helper") == "$metadata" ]]
    cmp "$helper" "$bin/fish"
done
[[ $bin/unrelated -ef $bin/fish ]]
inode=$(stat -c '%i' "$bin/fish_indent")
public_root_split_fish_labels "$root" "$contexts"
[[ $(stat -c '%i' "$bin/fish_indent") == "$inode" ]]

rm "$bin/fish_indent"
ln "$bin/fish" "$bin/fish_indent"
printf '/usr/bin/.* -- system_u:object_r:bin_t:s0\n' > "$contexts"
public_root_split_fish_labels "$root" "$contexts"
[[ $bin/fish_indent -ef $bin/fish ]]

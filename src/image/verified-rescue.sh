#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke verified rescue: %s\n' "$*" >&2; exit 1; }
case ${1:-} in
    verify)
        [[ $# == 3 ]] || fail 'verify requires the container and its recipe'
        image=$2 recipe=$3 ;;
    open)
        [[ $# == 1 && $EUID == 0 ]] || fail 'open requires root'
        recipe=/usr/share/uke-verified-rescue/recipe.json
        image=/usr/share/uke-verified-rescue/rescue.verity ;;
    *) fail 'use verify CONTAINER RECIPE or open' ;;
esac
action=$1
[[ -f $image && ! -L $image && -f $recipe && ! -L $recipe ]] || fail 'missing regular recovery files'
exec 3<"$image" 4<"$recipe"
[[ -f /proc/self/fd/3 && -f /proc/self/fd/4 && $(stat -Lc %s /proc/self/fd/4) -le 16384 ]] ||
    fail 'invalid recovery files'
recipe_sum=$(sha256sum /proc/self/fd/4 | cut -d ' ' -f1)
if [[ $action == open ]]; then
    [[ $(stat -Lc '%u %a' /proc/self/fd/3 /proc/self/fd/4) == $'0 644\n0 644' ]] || fail 'untrusted file ownership or mode'
    # DNF authenticates the RPM. Bind the opened recipe to that installed
    # header, then let dm-verity authenticate blocks as they are read.
    [[ $(rpm -qf --qf '%{NAME}\t%{FILEDIGESTALGO}\n' -- "$recipe") == $'uke-verified-rescue\t8' ]] ||
        fail 'recovery recipe lacks its expected RPM owner'
    rpm -q --qf '[%{FILENAMES}\t%{FILEDIGESTS}\n]' uke-verified-rescue |
        awk -F '\t' -v p="$recipe" -v digest="$recipe_sum" '$1==p {count++; matched=($2==digest)} END {exit !(count==1 && matched)}' ||
        fail 'recovery recipe differs from its installed RPM digest'
fi
values=$(jq -er '
    def uint($min; $max): type=="number" and floor==. and .>=$min and .<=$max;
    select(.schema_version==1 and .artifact_kind=="uke-verified-rescue" and
      ((.kernel_rpm_evr|test("^7[.]3[.][0-9]+-[1-9][0-9]*[.]fc46$")) or
       (.kernel_rpm_evr=="7.4.0-20.fc46" and .kernel_release=="7.4.0-20-senemos-development" and
        .kernel_source_commit=="d76c1b289d67cc50b73664da5d658d125360eaab")) and
      (.kernel_release|test("^[a-z0-9][a-z0-9.-]{0,63}$")) and
      (.kernel_source_commit|test("^[0-9a-f]{40}$")) and
      ([.boot_sha256,.rescue_boot_sha256,.container_sha256,.root_hash,.salt] |
          all(type=="string" and test("^[0-9a-f]{64}$"))) and
      (.layout | .schema_version==1 and .format==1 and .hash=="sha256" and
          .superblock==false and .data_block_size==4096 and .hash_block_size==4096 and
          (.container_bytes|uint(16777216;1073741824)) and
          (.data_blocks|uint(4096;262144)) and (.hash_blocks|uint(1;2065)) and
          .data_bytes==(.data_blocks*4096) and .hash_offset_bytes==.data_bytes and
          .hash_bytes==(.hash_blocks*4096) and (.tail_padding_bytes|uint(0;4096)) and
          .container_bytes==(.data_bytes+.hash_bytes+.tail_padding_bytes)))
    | [.layout.container_bytes,.layout.data_blocks,.layout.hash_offset_bytes,.container_sha256,.root_hash,.salt,.kernel_release] | @tsv
' /proc/self/fd/4)
IFS=$'\t' read -r capacity blocks offset container root salt kernel_release <<< "$values"
[[ $(stat -Lc %s /proc/self/fd/3) == "$capacity" ]] || fail 'recovery image capacity differs'
args=(--no-superblock --format=1 --hash=sha256 --data-block-size=4096 --hash-block-size=4096
    --data-blocks="$blocks" --hash-offset="$offset" --salt="$salt")
if [[ $action == verify ]]; then
    veritysetup verify "${args[@]}" /proc/self/fd/3 /proc/self/fd/3 "$root"
    [[ $(sha256sum /proc/self/fd/3 | cut -d ' ' -f1) == "$container" ]] || fail 'container differs from its recipe'
else
    [[ $(uname -r) == "$kernel_release" ]] || fail 'boot the matching kernel before opening this version'
    exec veritysetup open "${args[@]}" /proc/self/fd/3 uke-verified-rescue /proc/self/fd/3 "$root"
fi

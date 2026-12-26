#!/usr/bin/bash
# Host assembly only: record the original seed geometry inside the rescue root.
set -Eeuo pipefail
[[ ( $# == 4 || $# == 5 ) && -d $1 && ! -L $1 && -f $3 && ! -L $3 ]]
root=$(realpath "$1");bytes=$2;info=$(realpath "$3");minimum=$4
[[ $root != / && $bytes =~ ^[1-9][0-9]{0,10}$ ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=fastboot-singleboot-layout.sh
# shellcheck disable=SC1091
source "$here/fastboot-singleboot-layout.sh"
fastboot_rescue_kernel "$info" || { printf 'Rescue seed kernel metadata does not match a signed Fastboot cohort\n' >&2; exit 1; }
format=${5:-legacy}
layout=$(fastboot_seed_layout "$bytes" "$minimum" "$format") || {
    printf 'Rescue filesystem of %s bytes does not fit the %s seed contract of %s bytes\n' "$bytes" "$format" "$minimum" >&2
    exit 1
}
for path in usr usr/share usr/share/uke-rescue;do
 [[ ! -L $root/$path && ( ! -e $root/$path || -d $root/$path ) ]]
done
target=$root/usr/share/uke-rescue/seed-layout.json
[[ ! -e $target && ! -L $target ]]
install -d -m0755 "$root/usr/share/uke-rescue"
umask 022
jq -n --argjson layout "$layout" --argjson bytes "$bytes" --slurpfile kernel "$info" \
 '{schema_version:1,kind:"uke-rescue-seed-layout",seed_layout:$layout,
   source_filesystem_bytes:$bytes,kernel_release:$kernel[0].kernel_release,
   kernel_source_commit:$kernel[0].kernel_source_commit,
   layout_is_public_data:true,authorizes_key_release:false,authorizes_resume:false}' > "$target"
chmod 0644 "$target"

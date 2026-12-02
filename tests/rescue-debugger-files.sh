#!/usr/bin/env bash
# Owned files test the compact rescue omission before image composition.
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=../src/image/rescue-debugger-files.sh
# shellcheck disable=SC1091
source "$repo/src/image/rescue-debugger-files.sh"
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
root=$work/root
printers=/usr/share/gcc-16/python/libstdcxx/v6/printers.py
autoload=/usr/share/gdb/auto-load/usr/lib64/libstdc++.so.6.0.36-gdb.py
library=$root/usr/lib64/libstdc++.so.6.0.36
mkdir -p "$root${printers%/*}" "$root${autoload%/*}" "${library%/*}"
printf 'fixture runtime library\n' > "$library"
printf 'fixture debugger script\n' > "$root$printers"
cp -- "$root$printers" "$root$autoload"
chmod 0644 "$root$printers" "$root$autoload"
digest=$(sha256sum < "$root$printers")
{
    printf '/usr/share/gcc-16/python/libstdcxx/v6\tdrwxr-xr-x\t\n'
    printf '%s\t-rw-r--r--\t%s\n' "$printers" "${digest%% *}" "$autoload" "${digest%% *}"
} > "$work/header"
rescue_debugger_inventory "$work/header" > "$work/omissions"
[[ $(wc -l < "$work/omissions") == 2 ]]

cp -- "$work/header" "$work/foreign"
printf '/usr/share/gdb/auto-load/usr/lib64/libstdcpp.so.6.0.36-gdb.py\t-rw-r--r--\t%s\n' "${digest%% *}" >> "$work/foreign"
if rescue_debugger_inventory "$work/foreign" > "$work/refused" 2>&1; then exit 1; fi

printf 'unexpected alteration\n' >> "$root$printers"
if rescue_omit_debugger_files "$root" "$work/omissions"; then exit 1; fi
[[ -f $root$printers && -f $root$autoload ]]
cp -- "$root$autoload" "$root$printers"
rescue_omit_debugger_files "$root" "$work/omissions"
[[ ! -e $root$printers && ! -e $root$autoload &&
    $(<"$library") == 'fixture runtime library' ]]
printf '%s\n' 'Compact rescue omits only the matching non-executable GDB helpers'

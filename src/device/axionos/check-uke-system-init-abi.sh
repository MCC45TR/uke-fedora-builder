#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Read-only ELF compatibility check. This does not admit a package or an image.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 3 && -f $1 && -f $2 && $3 =~ ^[0-9a-f]{64}$ ]]
stock=$(realpath -e -- "$1")
replacement=$(realpath -e -- "$2")
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
debugfs -R "dump /system/bin/init $work/stock-init" "$stock" 2> "$work/debugfs.log"
printf '%s  %s\n' "$3" "$work/stock-init" | sha256sum --check --strict --quiet
# Match the runtime ABI of the init loaded from this exact system image.
for input in "$work/stock-init" "$replacement"; do
    if [[ $input == "$work/stock-init" ]]; then report=stock; else report=replacement; fi
    readelf -hW "$input" > "$work/$report.header"
    grep -Eq '^[[:space:]]*Machine:[[:space:]]+AArch64$' "$work/$report.header"
    grep -Eq '^[[:space:]]*Data:.*little endian' "$work/$report.header"
    readelf -lW "$input" > "$work/$report.segments"
    sed -nE 's/^.*Requesting program interpreter: ([^]]+)\].*$/\1/p' "$work/$report.segments" > "$work/$report.interpreter"
    [[ -s $work/$report.interpreter ]]
    readelf -dW "$input" > "$work/$report.dynamic"
    sed -nE 's/^.*\(NEEDED\).*\[([^]]+)\].*$/\1/p' "$work/$report.dynamic" | sort > "$work/$report.libraries"
    [[ -s $work/$report.libraries ]]
done
cmp "$work/stock.interpreter" "$work/replacement.interpreter"
cmp "$work/stock.libraries" "$work/replacement.libraries"

# The replacement must resolve its strong dynamic imports against the
# libraries installed in the stock system's bootstrap namespace.
mkdir -- "$work/libraries"
while IFS= read -r library; do
    [[ $library =~ ^lib[A-Za-z0-9_+.-]+\.so$ ]]
    case $library in
        libc.so|libdl.so|libm.so) libdir=/system/lib64/bootstrap ;;
        *) libdir=/system/lib64 ;;
    esac
    debugfs -R "dump $libdir/$library $work/libraries/$library" "$stock" 2>> "$work/debugfs.log"
    [[ -s $work/libraries/$library ]]
done < "$work/stock.libraries"
dynamic_symbols() {
    local selection=$1
    shift
    readelf --wide --dyn-syms "$@" | awk -v selection="$selection" '
        $1 ~ /^[0-9]+:$/ {
            # AArch64 IFUNC may show as the multi-field type <OS specific>: 10.
            for (column = 5; column + 3 <= NF; column++) {
                bind = $column
                if (bind !~ /^(GLOBAL|WEAK|UNIQUE)$/) continue
                visibility = $(column + 1)
                section = $(column + 2)
                symbol = $(column + 3)
                if (selection == "imports" && bind == "GLOBAL" && section == "UND") print symbol
                if (selection == "exports" && section != "UND" && visibility ~ /^(DEFAULT|PROTECTED)$/) {
                    if (symbol ~ /@@/) {
                        name = symbol
                        sub(/@@.*/, "", name)
                        print name
                        sub(/@@/, "@", symbol)
                    }
                    print symbol
                }
                break
            }
        }
    ' | sort -u
}
dynamic_symbols exports "$work/libraries/"*.so > "$work/exports"
dynamic_symbols imports "$replacement" > "$work/imports"
[[ -s $work/exports && -s $work/imports ]]
comm -23 "$work/imports" "$work/exports" > "$work/missing-imports"
if [[ -s $work/missing-imports ]]; then
    printf 'AxionOS bootstrap libraries do not export these required symbols\n' >&2
    cat "$work/missing-imports" >&2
    exit 1
fi

printf 'AxionOS ARM64 init ELF check passed for %s direct libraries and %s strong symbols\n' \
    "$(wc -l < "$work/stock.libraries")" "$(wc -l < "$work/imports")"

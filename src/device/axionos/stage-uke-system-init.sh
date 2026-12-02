#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the source-built second-stage init for the pinned AxionOS system image.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 3 ]] || {
    printf 'Usage: %s STOCK_SYSTEM_IMAGE INIT_BUILD_DIRECTORY NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}
stock=$(realpath -e -- "$1")
build=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
[[ -f $stock && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
lock=$profile/logical-images.json
work=$(mktemp -d -- "${output%/*}/.axion-system-init.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT

for path in init init-build.json resolved-manifest.xml; do [[ -f $build/$path && ! -L $build/$path ]]; done
stock_image_sha=$(jq -er '.stock_system.image_sha256' "$lock")
stock_init_sha=$(jq -er '.stock_system.init_sha256' "$lock")
built_init_sha=$(jq -er --slurpfile source "$profile/init-source.json" '
    select(.schema_version == 1 and .target == "init_second_stage" and .source == $source[0] and
           .spoof_safetynet == false) |
    .init_sha256 | select(test("^[a-f0-9]{64}$"))
' "$build/init-build.json")
manifest_sha=$(jq -er '.platform_manifest_sha256 | select(test("^[a-f0-9]{64}$"))' "$profile/init-source.json")
jq -e --arg sha "$manifest_sha" '.resolved_manifest_sha256 == $sha' "$build/init-build.json" > /dev/null
printf '%s  %s\n' "$manifest_sha" "$build/resolved-manifest.xml" | sha256sum --check --strict --quiet
if [[ $built_init_sha == "$stock_init_sha" ]]; then
    printf 'AxionOS needs the rebuilt second-stage init before it can preserve bootloader state\n' >&2
    exit 1
fi
printf '%s  %s\n' "$stock_image_sha" "$stock" "$built_init_sha" "$build/init" | sha256sum --check --strict --quiet
if grep -aFq 'oplusboot.verifiedbootstate' "$build/init"; then
    printf 'The AxionOS replacement init still contains the stock boot-state override\n' >&2
    exit 1
fi
debugfs -R "dump /system/bin/init $work/stock-init" "$stock" 2> "$work/debugfs.log"
printf '%s  %s\n' "$stock_init_sha" "$work/stock-init" | sha256sum --check --strict --quiet

# Match the runtime ABI of the init loaded from this exact system image.
for input in "$work/stock-init" "$build/init"; do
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
dynamic_symbols imports "$build/init" > "$work/imports"
[[ -s $work/exports && -s $work/imports ]]
comm -23 "$work/imports" "$work/exports" > "$work/missing-imports"
if [[ -s $work/missing-imports ]]; then
    printf 'AxionOS bootstrap libraries do not export these required symbols\n' >&2
    cat "$work/missing-imports" >&2
    exit 1
fi

result=$work/result
mkdir -p "$result/system/system/bin"
install -m755 "$build/init" "$result/system/system/bin/init"
printf '%s  %s\n' "$built_init_sha" "$result/system/system/bin/init" | sha256sum --check --strict --quiet
install -m644 "$build/init-build.json" "$result/"
mv -T --no-clobber "$result" "$output"
[[ ! -e $result ]]

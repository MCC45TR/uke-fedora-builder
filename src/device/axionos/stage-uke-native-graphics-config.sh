#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Prepare the AxionOS native graphics files for the offline image producer.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'AxionOS graphics staging: %s\n' "$*" >&2; exit 1; }
[[ ( $# == 4 || ( $# == 5 && $5 == --activate-turnip ) ) &&
   -d $1 && -d $2 && $3 =~ ^[0-9a-f]{64}$ && ! -e $4 && ! -L $4 ]] ||
    fail 'expected STOCK_DEVICE_TREE GRAPHICS_EXPORT INVENTORY_SHA256 NEW_OUTPUT [--activate-turnip]'
stock=$(realpath -e -- "$1")
graphics=$(realpath -e -- "$2")
output=$(realpath -m -- "$4")
[[ -d ${output%/*} && $stock != "$graphics" &&
   $output != "$stock/"* && $output != "$graphics/"* ]] ||
    fail 'output must be outside the input trees'

here=$(dirname -- "$(realpath -e -- "$0")")
profile=$here/uke-2.9-20261123
work=$(mktemp -d -- "${output%/*}/.axion-graphics-config.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
result=$work/result
mkdir -p -- "$result"/vendor/{bin/hw,lib64/hw,etc/init,etc/vintf/manifest}

inventory=$graphics/SHA256SUMS
[[ -f $inventory && ! -L $inventory && $(stat -c %s "$inventory") -le 8192 ]] ||
    fail 'missing or oversized graphics inventory'
cp -- "$inventory" "$work/SHA256SUMS"
printf '%s  %s\n' "$3" "$work/SHA256SUMS" | sha256sum --check --strict --status ||
    fail 'graphics inventory digest mismatch'

runtime_files=(
    vendor/bin/hw/android.hardware.composer.hwc3-service.drm
    vendor/bin/hw/android.hardware.graphics.allocator-service.minigbm
    vendor/lib64/drm_hwcomposer_atom_reporter.so
    vendor/lib64/libminigbm_gralloc.so
    vendor/lib64/libminigbm_gralloc4_utils.so
    vendor/lib64/hw/mapper.minigbm.so
    vendor/lib64/hw/gralloc.minigbm.so
    vendor/etc/init/{allocator,hwc3-drm}.rc
    vendor/etc/vintf/manifest/{allocator,hwc3-drm,mapper.minigbm}.xml
)
# Consume only the runtime paths from the producer inventory.
for path in resolved-manifest.xml "${runtime_files[@]}"; do
    hash=$(awk -v path="$path" '$2 == path {print $1}' "$work/SHA256SUMS")
    [[ $hash =~ ^[0-9a-f]{64}$ &&
       -f $graphics/$path && $(realpath -e -- "$graphics/$path") == "$graphics/$path" ]] ||
        fail "missing, duplicate or redirected export file $path"
    mode=0644
    if [[ $path == vendor/bin/* ]]; then mode=0755; fi
    install -m "$mode" -- "$graphics/$path" "$result/$path"
    printf '%s  %s\n' "$hash" "$result/$path" | sha256sum --check --strict --status ||
        fail "graphics export digest mismatch for $path"
done
cmp -s -- "$profile/init-platform-lock.xml" "$result/resolved-manifest.xml" ||
    fail 'graphics export uses a different Android platform lock'
if (( $# == 5 )); then
    install -m644 -- /dev/null "$result/vendor/lib64/hw/vulkan.freedreno.so"
fi

# Only small configuration directories are needed for the merge check.
for part in vendor odm; do
    mkdir -p -- "$work/merged/$part/etc"
    for path in etc/init etc/vintf; do
        [[ -d $stock/$part/$path && $(realpath -e -- "$stock/$part/$path") == "$stock/$part/$path" ]] ||
            fail "missing or redirected stock directory $part/$path"
        cp -a -- "$stock/$part/$path" "$work/merged/$part/$path"
    done
    for path in "$stock/$part"/manifest.xml "$stock/$part"/etc/manifest*.xml; do
        [[ -e $path || -L $path ]] || continue
        cp -a -- "$path" "$work/merged/${path#"$stock/"}"
    done
done

: > "$result/remove.tsv"
while read -r hash path action; do
    original=$work/merged/$path
    [[ -f $original && $(realpath -e -- "$original") == "$original" ]] ||
        fail "missing or redirected stock file $path"
    printf '%s  %s\n' "$hash" "$original" | sha256sum --check --strict --status ||
        fail "unexpected stock graphics file $path"
    case $action in
        remove) rm -- "$original"
            printf '%s\t%s\n' "$hash" "$path" >> "$result/remove.tsv" ;;
        filter) xsltproc --nonet "$profile/native-graphics-stock-manifests.xsl" "$original" > "$result/$path" ;;
        keep) ;;
        *) fail "unknown stock graphics action $action" ;;
    esac
done < "$profile/native-graphics-stock-config.tsv"

for path in "${runtime_files[@]}"; do
    if [[ $path == vendor/etc/* ]]; then
        [[ ! -e $work/merged/$path && ! -L $work/merged/$path ]] ||
            fail "native graphics path already exists in stock: $path"
    fi
done
cp -a -- "$result/vendor/etc/." "$work/merged/vendor/etc/"
bash "$here/verify-uke-native-graphics-config.sh" "$work/merged" "$result"
printf '%s\n' "$3" > "$result/export-inventory.sha256"
(cd "$result"; find vendor -type f -print0 | sort -z | xargs -0 sha256sum
 sha256sum export-inventory.sha256 resolved-manifest.xml remove.tsv) > "$result/SHA256SUMS"
mv -T --no-clobber -- "$result" "$output"
[[ ! -e $result ]]

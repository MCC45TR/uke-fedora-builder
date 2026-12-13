#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Check the two device partitions of an assembled native graphics image.
set -Eeuo pipefail
export LC_ALL=C
shopt -s nullglob

fail() { printf 'AxionOS graphics configuration: %s\n' "$*" >&2; exit 1; }
[[ $# == 2 && -d $1 && -d $2 ]] || fail 'expected DEVICE_TREE GRAPHICS_EXPORT'
tree=$(realpath -e -- "$1")
export_tree=$(realpath -e -- "$2")
[[ $tree != "$export_tree" ]] || fail 'device tree and graphics export must be distinct'

for part in vendor odm; do
    for path in "$part/etc/init" "$part/etc/vintf" "$part/etc/vintf/manifest"; do
        [[ -d $tree/$path && $(realpath -e -- "$tree/$path") == "$tree/$path" ]] ||
            fail "missing or redirected $path"
    done
done

for path in etc/init/{allocator,hwc3-drm}.rc etc/vintf/manifest/{allocator,hwc3-drm,mapper.minigbm}.xml; do
    file=$tree/vendor/$path
    expected=$export_tree/vendor/$path
    [[ -f $file && $(realpath -e -- "$file") == "$file" &&
       -f $expected && $(realpath -e -- "$expected") == "$expected" ]] &&
        cmp -s -- "$file" "$expected" || fail "installed vendor/$path differs from the graphics export"
done

device_manifests=("$tree"/{vendor,odm}/etc/vintf/manifest*.xml
    "$tree"/{vendor,odm}/etc/vintf/manifest/*.xml "$tree"/odm/etc/manifest*.xml
    "$tree"/{vendor,odm}/manifest.xml)
declare -A counts=([composer]=0 [allocator]=0 [mapper]=0)
for manifest in "${device_manifests[@]}"; do
    # The pre-Treble paths outside etc/vintf are optional.
    [[ -e $manifest || -L $manifest ]] || continue
    [[ -f $manifest && $(realpath -e -- "$manifest") == "$manifest" ]] ||
        fail "redirected device manifest ${manifest#"$tree/"}"
    xmllint --nonet --xpath 'boolean(/manifest[@type="device"])' "$manifest" | grep -qx true ||
        fail "invalid device manifest ${manifest#"$tree/"}"
    while IFS=$'\t' read -r role expected selector requirement; do
        count=$(xmllint --nonet --xpath "count($selector)" "$manifest")
        if (( count )); then
            [[ $count == 1 && $manifest == "$tree/vendor/etc/vintf/manifest/$expected" ]] &&
                [[ $(xmllint --nonet --xpath "boolean($selector$requirement)" "$manifest") == true ]] ||
                fail "conflicting $role in ${manifest#"$tree/"}"
            counts[$role]=$((counts[$role] + 1))
        fi
    done <<'HALS'
composer	hwc3-drm.xml	/manifest/hal[name="android.hardware.graphics.composer3" or name="android.hardware.graphics.composer"]	[@format="aidl" and name="android.hardware.graphics.composer3" and version="4" and interface[name="IComposer" and instance="default"]]
allocator	allocator.xml	/manifest/hal[name="android.hardware.graphics.allocator"]	[@format="aidl" and version="2" and interface[name="IAllocator" and instance="default"]]
mapper	mapper.minigbm.xml	/manifest/hal[name="mapper" or name="android.hardware.graphics.mapper"]	[@format="native" and name="mapper" and version="5.0" and interface[instance="minigbm"]]
HALS
done
for role in composer allocator mapper; do
    [[ ${counts[$role]} == 1 ]] || fail "missing native $role manifest"
done

init_rules=("$tree"/{vendor,odm}/etc/init/*.rc)
for file in "${init_rules[@]}"; do
    [[ -f $file && $(realpath -e -- "$file") == "$file" ]] ||
        fail "redirected init file ${file#"$tree/"}"
done
awk -v root="$tree" '
    $1 != "service" {next}
    $2 == "vendor.qti.hardware.display.allocator" ||
    $2 == "vendor.qti.hardware.display.composer" ||
    $3 ~ /^\/vendor\/bin\/hw\/vendor\.qti\.hardware\.display\.(allocator|composer)-service$/ {
        print "stock graphics service in " FILENAME > "/dev/stderr"
        bad = 1
    }
    $2 == "vendor.graphics.allocator" ||
    $3 == "/vendor/bin/hw/android.hardware.graphics.allocator-service.minigbm" {
        if (FILENAME != root "/vendor/etc/init/allocator.rc") bad = 1
        allocator++
    }
    $2 == "vendor.hwcomposer-3" ||
    $3 == "/vendor/bin/hw/android.hardware.composer.hwc3-service.drm" {
        if (FILENAME != root "/vendor/etc/init/hwc3-drm.rc") bad = 1
        composer++
    }
    END {exit (bad || allocator != 1 || composer != 1)}
' "${init_rules[@]}" || fail 'init must declare one native Composer and Allocator without the stock providers'

printf '%s\n' 'Verified native graphics declarations across vendor and odm.'

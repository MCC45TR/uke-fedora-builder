#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS graphics: %s\n' "$*" >&2; exit 1; }

[[ $# == 4 && -d $1 && -d $2 && -f $3 && ! -L $3 && ! -e $4 && ! -L $4 ]] ||
    fail "usage: ${0##*/} EXTRACTED_MICA_VENDOR AOSP_MSM_VENDOR TURNIP_ANDROID_HAL NEW_VENDOR_OVERLAY"
mica=$(realpath -e -- "$1")
aosp=$(realpath -e -- "$2")
turnip=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
work=$(mktemp -d -- "${output%/*}/.gbos-msm-graphics.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
overlay=$work/vendor
mkdir -p -- "$overlay/"{bin/hw,lib64/hw,etc/init,etc/vintf/manifest}

composer=android.hardware.composer.hwc3-service.drm
allocator=android.hardware.graphics.allocator-service.minigbm
allocator_aidl=android.hardware.graphics.allocator-V3-ndk.so
composer_aidl=android.hardware.graphics.composer3-V5-ndk.so
allocator_service=vendor.qti.hardware.display.allocator
composer_service=vendor.hwcomposer-3
manifest=etc/vintf/manifest

check_manifest() {
    local name=$1 fragment=$2 version=$3 fqname=$4 format=$5 paths=("$mica/etc/vintf")
    [[ ! -d $mica/odm/etc/vintf ]] || paths+=("$mica/odm/etc/vintf")
    find "${paths[@]}" -type f -name '*.xml' -print0 > "$work/fragments"
    while IFS= read -r -d '' file; do
        if [[ $file == "$mica/$fragment" ]]; then
            [[ $(xmllint --nonet --xpath "count(/manifest/hal)" "$file") == 1 &&
               $(xmllint --nonet --xpath "count(/manifest/hal[@format='$format'][name='$name'][fqname='$fqname']$version)" "$file") == 1 ]] ||
                fail "unexpected Mica declaration in $fragment"
        else
            [[ $(xmllint --nonet --xpath "count(/manifest/hal[name='$name'])" "$file") == 0 ]] ||
                fail "duplicate Mica declaration for $name in ${file#"$mica/"}"
        fi
    done < "$work/fragments"
    [[ -s $mica/$fragment && ! -L $mica/$fragment ]] || fail "missing Mica fragment $fragment"
}

check_manifest android.hardware.graphics.composer3 "$manifest/hwc3-drm.xml" '[version="5"]' IComposer/default aidl
check_manifest android.hardware.graphics.allocator "$manifest/$allocator_service-service.xml" '[version="2"]' IAllocator/default aidl
check_manifest mapper "$manifest/mapper.qti.xml" '' '@5.0/qti' native
grep -Fxq "service $composer_service /vendor/bin/hw/$composer" "$mica/etc/init/hwc3-drm.rc" || fail 'unexpected Mica Composer init service'
allocator_rc=etc/init/$allocator_service-service.rc
old_service="service $allocator_service /vendor/bin/hw/$allocator_service-service"
[[ $(grep -Fxc "$old_service" "$mica/$allocator_rc") == 1 ]] || fail 'unexpected Mica allocator init service'
grep -Fxq 'ro.hardware.vulkan=adreno' "$mica/build.prop" || fail 'unexpected Mica Vulkan selection'

required=(
    "bin/hw/$composer" "bin/hw/$allocator"
    "lib64/$allocator_aidl" lib64/drm_hwcomposer_atom_reporter.so
    lib64/libminigbm_gralloc.so lib64/libminigbm_gralloc4_utils.so
    lib64/hw/mapper.minigbm.so lib64/hw/gralloc.minigbm.so
)

check_elf() {
    local file=$1 path=$2
    readelf -h -- "$file" > "$work/header"
    readelf -l --wide -- "$file" > "$work/program"
    readelf -n --wide -- "$file" > "$work/notes"
    readelf -d --wide -- "$file" > "$work/dynamic"
    readelf --dyn-syms --wide -- "$file" > "$work/symbols"
    grep -Eq '^  Class: +ELF64$' "$work/header" &&
        grep -Eq '^  Machine: +AArch64$' "$work/header" &&
        grep -Eq '^  Type: +DYN' "$work/header" &&
        grep -Eq '^  Android[[:space:]]' "$work/notes" || fail "unexpected Android ELF identity at $path"
    if [[ $path == bin/* ]]; then
        grep -Fq '[Requesting program interpreter: /system/bin/linker64]' "$work/program" ||
            fail "unexpected Android interpreter at $path"
    else
        ! grep -Fq 'Requesting program interpreter:' "$work/program" || fail "unexpected ELF interpreter at $path"
    fi
    if grep -Eq '(GLIBC_|libc\.so\.6|\(RPATH\)|\(RUNPATH\)|\[(vendor\.qti\.hardware\.display\.|lib(sdm|gsl|adreno_utils|displaydebug|mapperutils|gralloc\.|gralloccore|grallocutils|llvm-glnext|desktopatoms)))' \
        "$work/dynamic" "$work/symbols"; then
        fail "unexpected runtime or downstream graphics dependency at $path"
    fi
}

depends_on() {
    awk -F'[][]' -v name="$1" '/\(NEEDED\)/ && $2 == name { matched = 1 } END { exit !matched }' "$work/dynamic" ||
        fail "missing dependency on $1 at $path"
}

exports() {
    awk -v symbol="$1" -v type="$2" '
        $4 == type && $5 == "GLOBAL" && $6 == "DEFAULT" && $7 ~ /^[0-9]+$/ && $8 == symbol { found = 1 }
        END { exit !found }
    ' "$work/symbols" || fail "missing export $1 at $path"
}

for path in "${required[@]}" lib64/hw/vulkan.adreno.so; do
    source=$aosp/$path
    [[ $path != lib64/hw/vulkan.adreno.so ]] || source=$turnip
    [[ -s $source && -f $source && ! -L $source ]] || fail "missing graphics artifact $path"
    target=$overlay/$path
    mode=644
    [[ $path != bin/* ]] || mode=755
    install -m "$mode" -- "$source" "$target"
    check_elf "$target" "$path"
    case $path in
        "bin/hw/$composer") depends_on "$composer_aidl"; depends_on libdrm.so ;;
        "bin/hw/$allocator") depends_on "$allocator_aidl"; depends_on libminigbm_gralloc.so ;;
        "lib64/$allocator_aidl")
            [[ $(awk -F'[][]' '/\(SONAME\)/ {print $2}' "$work/dynamic") == "$allocator_aidl" ]] || fail 'incorrect allocator SONAME'
            depends_on android.hardware.graphics.common-V7-ndk.so ;;
        lib64/libminigbm_gralloc.so)
            strings -a -- "$target" > "$work/strings"
            grep -Fq 'DRM_IOCTL_MSM_GEM_NEW failed' "$work/strings" || fail 'minigbm is missing the MSM backend' ;;
        lib64/hw/mapper.minigbm.so)
            depends_on libminigbm_gralloc.so
            exports AIMapper_loadIMapper FUNC
            exports ANDROID_HAL_MAPPER_VERSION OBJECT ;;
        lib64/hw/gralloc.minigbm.so)
            depends_on libminigbm_gralloc.so
            exports HMI OBJECT ;;
        lib64/hw/vulkan.adreno.so) exports HMI OBJECT ;;
    esac
done

# The Mica media service listens for this allocator service's restart property.
awk -v was="$old_service" -v now="service $allocator_service /vendor/bin/hw/$allocator" '
    $0 == was { print now; next } { print }
' "$mica/$allocator_rc" > "$overlay/$allocator_rc"
cat > "$overlay/$manifest/$allocator_service-service.xml" <<'XML'
<manifest version="9.0" type="device">
    <hal format="aidl">
        <name>android.hardware.graphics.allocator</name>
        <version>3</version>
        <fqname>IAllocator/default</fqname>
    </hal>
</manifest>
XML
cat > "$overlay/$manifest/mapper.qti.xml" <<'XML'
<manifest version="9.0" type="device">
    <hal format="native">
        <name>mapper</name>
        <fqname>@5.0/minigbm</fqname>
    </hal>
</manifest>
XML
# Mesa's Android NDK build queries the minigbm gralloc metadata via libhardware.
awk '!/^ro\.hardware\.gralloc\??=/{print} END {print "ro.hardware.gralloc=minigbm"}' \
    "$mica/build.prop" > "$overlay/build.prop"

mv -nT -- "$overlay" "$output"
[[ ! -d $overlay ]] || fail 'output appeared during staging'

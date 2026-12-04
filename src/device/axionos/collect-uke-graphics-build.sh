#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Export the fitted native vendor binaries and their source fragments.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'AxionOS graphics export: %s\n' "$*" >&2; exit 1; }
[[ $# == 5 && -d $1 && -d $2 && -f $3 && -d $4 && ! -e $5 && ! -L $5 ]] ||
    fail 'expected AXION_CHECKOUT PRODUCT_OUT RESOLVED_MANIFEST PRODUCT_STAGE NEW_OUTPUT'
source=$(realpath -e -- "$1")
product=$(realpath -e -- "$2")
manifest=$(realpath -e -- "$3")
stage=$(realpath -e -- "$4")
output=$(realpath -m -- "$5")
[[ -d ${output%/*} && $output != "$source" && $output != "$source/"* &&
   $output != "$product" && $output != "$product/"* ]] || fail 'output must be outside platform and product trees'

here=$(dirname -- "$(realpath -e -- "$0")")
profile=$here/uke-2.9-20261123
cmp -s -- "$profile/init-platform-lock.xml" "$manifest" || fail 'unexpected platform manifest'
(cd -- "$stage"; sha256sum -c --strict --quiet SHA256SUMS)
cmp -s -- "$stage/aosp_arm64.mk" "$source/build/make/target/product/aosp_arm64.mk" ||
    fail 'the working product differs from the staged graphics product'
cmp -s -- "$stage/ResourceManager.cpp" "$source/external/drm_hwcomposer/drm/ResourceManager.cpp" ||
    fail 'drm_hwcomposer differs from the staged graphics source'

composer=android.hardware.composer.hwc3-service.drm
allocator=android.hardware.graphics.allocator-service.minigbm
composer_aidl=android.hardware.graphics.composer3-V4-ndk.so
allocator_aidl=android.hardware.graphics.allocator-V2-ndk.so
files=(
    "bin/hw/$composer"
    "bin/hw/$allocator"
    lib64/drm_hwcomposer_atom_reporter.so
    lib64/libminigbm_gralloc.so
    lib64/libminigbm_gralloc4_utils.so
    lib64/hw/mapper.minigbm.so
    lib64/hw/gralloc.minigbm.so
)
work=$(mktemp -d -- "${output%/*}/.axion-graphics-export.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
result=$work/result
mkdir -p -- "$result"/{vendor/bin/hw,vendor/lib64/hw,vendor/etc/init,vendor/etc/vintf/manifest,needed}
while read -r digest path destination; do
    file=$source/$path
    installed=$product/vendor/$destination
    [[ -f $file && $(realpath -e -- "$file") == "$file" ]] || fail "missing source fragment $path"
    printf '%s  %s\n' "$digest" "$file" | sha256sum -c --strict --quiet
    [[ -f $installed && $(realpath -e -- "$installed") == "$installed" ]] &&
        cmp -s -- "$file" "$installed" || fail "missing or different installed fragment vendor/$destination"
    install -m644 -- "$installed" "$result/vendor/$destination"
done <<'FRAGMENTS'
6399fd2e6ab2b4297a64eac9d3593d9c4dd9c0cfd12094ac75f3858f1ff7ad4e external/minigbm/cros_gralloc/aidl/allocator.rc etc/init/allocator.rc
35476a3d2e05a5e53b0620c2f7a8c2f38d9632abde27d5afd5fd5c931d791001 external/minigbm/cros_gralloc/aidl/allocator.xml etc/vintf/manifest/allocator.xml
f0ac3ccce6dc2c0e9e129cad271c92192f7e19d8b3efa7c8f88e2eb80574819f external/minigbm/cros_gralloc/mapper_stablec/mapper.minigbm.xml etc/vintf/manifest/mapper.minigbm.xml
4dc24ee1cd109644dbebcc0e4b4ef60bee2dda2c9f21ca38bbfc4a5de085a0a9 external/drm_hwcomposer/hwc3/hwc3-drm.rc etc/init/hwc3-drm.rc
6b891e5d58cadc73f7a34de0312a8398076276242bccf536a47acc224f04fc7c external/drm_hwcomposer/hwc3/hwc3-drm.xml etc/vintf/manifest/hwc3-drm.xml
FRAGMENTS
for path in "${files[@]}"; do
    file=$product/vendor/$path
    [[ -s $file && -f $file && $(realpath -e -- "$file") == "$file" ]] || fail "missing output $path"
    readelf --file-header --program-headers --dynamic --dyn-syms --wide "$file" > "$work/elf"
    grep -Eq '^  Class: +ELF64$' "$work/elf" &&
        grep -Eq '^  Machine: +AArch64$' "$work/elf" &&
        grep -Eq '^  Data: +2.s complement, little endian$' "$work/elf" &&
        grep -Eq '^  Type: +DYN ' "$work/elf" || fail "bad Android ELF $path"
    if grep -Eq 'GLIBC_|__ndk1|\(RPATH\)|\(RUNPATH\)' "$work/elf"; then fail "foreign ABI or runtime search path in $path"; fi
    needed=$result/needed/${path##*/}.txt
    awk -F'[][]' '/\(NEEDED\)/ {print $2}' "$work/elf" > "$needed"
    awk -v composer="$composer_aidl" -v allocator="$allocator_aidl" '
        /^android\.hardware\.graphics\.composer3-V[0-9]+-ndk\.so$/ && $0 != composer {exit 1}
        /^android\.hardware\.graphics\.allocator-V[0-9]+-ndk\.so$/ && $0 != allocator {exit 1}
    ' "$needed" || fail "unexpected graphics interface revision for $path"
    case $path in
        bin/hw/"$composer")
            grep -Fxq "$composer_aidl" "$needed" && grep -Fxq drm_hwcomposer_atom_reporter.so "$needed" ||
                fail 'Composer does not link the fitted V4 interface and atom reporter'
            ;;
        bin/hw/"$allocator")
            grep -Fxq "$allocator_aidl" "$needed" && grep -Fxq libminigbm_gralloc.so "$needed" ||
                fail 'allocator does not link the fitted V2 interface and minigbm core'
            ;;
        lib64/hw/mapper.minigbm.so)
            grep -Fxq libminigbm_gralloc.so "$needed" || fail "missing fitted minigbm core for $path"
            mapper_symbol=$(awk '
                $4=="FUNC" && $5=="GLOBAL" && $7 ~ /^[0-9]+$/ && $8=="AIMapper_loadIMapper" {mapper=1}
                $3==4 && $4=="OBJECT" && $5=="GLOBAL" && $7 ~ /^[0-9]+$/ && $8=="ANDROID_HAL_MAPPER_VERSION" {
                    if (version++) exit 1
                    address=$2
                }
                END {if (!mapper || version != 1) exit 1; print address}
            ' "$work/elf") || fail 'stable mapper exports are missing'
            [[ $mapper_symbol =~ ^[0-9a-f]{16}$ ]] || fail 'invalid mapper version symbol'
            mapper_version=
            while read -r offset address length; do
                if ((16#$mapper_symbol >= address && 16#$mapper_symbol + 4 <= address + length)); then
                    mapper_offset=$((offset + 16#$mapper_symbol - address))
                    read -r mapper_version < <(od -An -j "$mapper_offset" -N4 -tu4 --endian=little "$file")
                    break
                fi
            done < <(awk '$1=="LOAD" {print $2,$3,$5}' "$work/elf")
            [[ $mapper_version == 5 ]] || fail 'stable mapper ELF does not advertise v5'
            ;;
        lib64/hw/gralloc.minigbm.so)
            grep -Fxq libminigbm_gralloc.so "$needed" || fail "missing fitted minigbm core for $path"
            awk '$4=="OBJECT" && $5=="GLOBAL" && $7 ~ /^[0-9]+$/ && $8=="HMI" {legacy=1} END {exit !legacy}' \
                "$work/elf" || fail 'legacy gralloc entry point is missing'
            ;;
    esac
    mode=644
    if [[ $path == bin/* ]]; then
        grep -Fq '[Requesting program interpreter: /system/bin/linker64]' "$work/elf" ||
            fail "unexpected Bionic interpreter in $path"
        mode=755
    fi
    install -m"$mode" -- "$file" "$result/vendor/$path"
done

install -m644 -- "$stage/aosp_arm64.mk" "$result/aosp_arm64.mk"
install -m644 -- "$manifest" "$result/resolved-manifest.xml"
(cd -- "$result"; find vendor needed -type f -print0 | sort -z | xargs -0 -r sha256sum > SHA256SUMS
 sha256sum aosp_arm64.mk resolved-manifest.xml >> SHA256SUMS)
mv -T --no-clobber -- "$result" "$output"
[[ ! -d $result ]]

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke Gatekeeper: %s\n' "$*" >&2; exit 1; }
[[ $# == 4 && -d $1 && -f $2 && -d $3 && ! -e $4 && ! -L $4 ]] ||
    fail "usage: ${0##*/} VERIFIED_UKE_FILES VERIFIED_SHA256 MICA_VENDOR NEW_OVERLAY"
stock=$(realpath -e -- "$1")
digests=$(realpath -e -- "$2")
mica=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
service=android.hardware.gatekeeper-service-qti
library=libqtigatekeeper.so
old_service=android.hardware.gatekeeper-service.trusty
work=$(mktemp -d -- "${output%/*}/.uke-gatekeeper.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT

for name in "$service" "$service.rc" "$library" manifest_cliffs.xml build.prop; do
    [[ -s $stock/$name && -f $stock/$name && ! -L $stock/$name ]] || fail "missing OEM input $name"
    expected=$(awk -v name="$name" '$2 == name {print $1}' "$digests")
    [[ $expected =~ ^[0-9a-f]{64}$ ]] || fail "missing or invalid digest for $name"
    printf '%s  %s\n' "$expected" "$stock/$name" | sha256sum --check --strict --status - ||
        fail "SHA-256 mismatch for $name"
done

keymaster=$mica/lib64/libkeymasterdeviceutils.so
for elf in "$stock/$service" "$stock/$library" "$keymaster"; do
    readelf -h -- "$elf" > "$work/header"
    grep -Eq 'Machine:[[:space:]]+AArch64$' "$work/header" || fail 'expected AArch64'
    readelf --notes --wide -- "$elf" > "$work/notes"
    grep -Eq '^  Android[[:space:]]' "$work/notes" || fail 'expected an Android ELF'
done
readelf -lW "$stock/$service" > "$work/service.segments"
grep -Fq 'Requesting program interpreter: /system/bin/linker64]' "$work/service.segments"
readelf -dW "$stock/$service" > "$work/service.dynamic"
grep -Eq '\(NEEDED\).*\[libqtigatekeeper\.so\]$' "$work/service.dynamic"
readelf -dW "$stock/$library" > "$work/library.dynamic"
grep -Eq '\(SONAME\).*\[libqtigatekeeper\.so\]$' "$work/library.dynamic"
grep -Eq '\(NEEDED\).*\[android\.hardware\.gatekeeper-V1-ndk\.so\]$' "$work/library.dynamic"
readelf -dW "$keymaster" > "$work/keymaster.dynamic"
grep -Eq '\(NEEDED\).*\[libukeqtee-client\.so\]$' "$work/keymaster.dynamic" ||
    fail 'the native Keymaster transport is missing'
keymaster_symbols='^_ZN(14keymasterutils14KeymasterUtils|15keymasterdevice15KeymasterBuffer)'
readelf --dyn-syms --wide "$stock/$library" |
    awk -v names="$keymaster_symbols" '$7=="UND" && $8 ~ names {print $8}' | sort -u > "$work/keymaster.imports"
grep -Fxq _ZN14keymasterutils14KeymasterUtils16qseecom_dev_initEv "$work/keymaster.imports"
readelf --dyn-syms --wide "$keymaster" |
    awk -v names="$keymaster_symbols" '$7!="UND" && $5=="GLOBAL" && $6=="DEFAULT" && $8 ~ names {print $8}' |
    sort -u > "$work/keymaster.exports"
comm -23 "$work/keymaster.imports" "$work/keymaster.exports" > "$work/missing"
[[ ! -s $work/missing ]] || fail 'the native Keymaster client lacks required Gatekeeper imports'

contract="/manifest/hal[@format='aidl'][name='android.hardware.gatekeeper'][fqname='IGatekeeper/default'][not(version) or version='1']"
for manifest in "$stock/manifest_cliffs.xml" "$mica/etc/vintf/manifest/$old_service.xml"; do
    [[ $(xmllint --nonet --xpath "count($contract)" "$manifest") == 1 ]] ||
        fail 'the stock and Mica manifests must both declare Gatekeeper AIDL v1'
done
[[ $(grep -Fxc "service vendor.gatekeeper_default /vendor/bin/hw/$service" "$stock/$service.rc") == 1 &&
   $(grep -Fxc 'on property:vendor.gatekeeper.is_security_level_spu=0' "$stock/$service.rc") == 1 ]] ||
    fail 'unexpected OEM Gatekeeper init contract'
old_rc=$mica/etc/init/$old_service.rc
[[ $(grep -Ec '^service vendor\.gatekeeper_default /vendor/bin/hw/android\.hardware\.gatekeeper-service\.trusty( |$)' "$old_rc") == 1 ]] &&
    grep -Fq '/dev/trusty-ipc-dev0' "$old_rc" || fail 'unexpected Mica Gatekeeper init contract'

result=$work/result
install -Dm755 "$stock/$service" "$result/bin/hw/$service"
install -Dm644 "$stock/$library" "$result/lib64/hw/$library"
mkdir -p "$result/etc/init"
cat > "$result/etc/init/$old_service.rc" <<'INIT'
service vendor.gatekeeper_default /vendor/bin/hw/android.hardware.gatekeeper-service-qti
    class early_hal
    user system
    group system
    disabled

on property:vendor.sys.listeners.registered=true && property:vendor.gatekeeper.is_security_level_spu=0
    start vendor.gatekeeper_default

on property:vendor.sys.listeners.registered=false
    stop vendor.gatekeeper_default

on property:init.svc.vendor.qseecomd=restarting
    stop vendor.gatekeeper_default

on property:init.svc.vendor.qseecomd=stopped
    stop vendor.gatekeeper_default
INIT
[[ -s $mica/build.prop ]] || fail 'the Mica build properties are missing'

# The native QTEE image uses the fitted secure world. Mica supplies
# desktop hypervisor defaults from system and vendor build properties.
awk '
    /^[[:blank:]]*(trusty\.security_vm\.enabled|ro\.boot\.hypervisor\.(vm\.supported|protected_vm\.supported|version))[[:blank:]]*=/ { next }
    { print }
    END {
        print "trusty.security_vm.enabled=0"
        print "ro.boot.hypervisor.vm.supported=0"
        print "ro.boot.hypervisor.protected_vm.supported=0"
        print "ro.boot.hypervisor.version=0"
    }
' "$mica/build.prop" > "$result/build.prop"

# Weaver and Secretkeeper in this Mica vendor image require its Trusty VM.
# Keep the AIDL Gatekeeper declaration for credential enrollment on Uke.
mkdir -p "$result/etc/vintf/manifest"
for declaration in \
    'android.hardware.weaver-service.android-desktop android.hardware.weaver IWeaver/default 3' \
    'android.hardware.security.secretkeeper.trusty android.hardware.security.secretkeeper ISecretkeeper/default 2'; do
    read -r fragment hal instance version <<< "$declaration"
    path=$mica/etc/vintf/manifest/$fragment.xml
    expected="/manifest[@version='9.0'][@type='device'][count(*)=1]/hal[@format='aidl'][count(*)=3][name='$hal'][version='$version'][fqname='$instance']"
    [[ $(xmllint --nonet --xpath "count($expected)" "$path") == 1 ]] ||
        fail "unexpected Mica Trusty manifest $fragment"
    printf '<manifest version="9.0" type="device"/>\n' > "$result/etc/vintf/manifest/$fragment.xml"
done

secretkeeper=android.hardware.security.secretkeeper.trusty.desktop.rc
[[ $(grep -Ec '^service vendor\.secretkeeper\.trusty /vendor/bin/hw/android\.hardware\.security\.secretkeeper\.trusty ' \
    "$mica/etc/init/$secretkeeper") == 1 ]] || fail 'unexpected Mica Secretkeeper init contract'
printf '# The native Uke QTEE profile has no Trusty Secretkeeper provider.\n' > "$result/etc/init/$secretkeeper"

for setting in vendor.gatekeeper.disable_spu=true vendor.gatekeeper.is_security_level_spu=0; do
    [[ $(grep -Fxc "$setting" "$stock/build.prop") == 1 ]] || fail "unexpected OEM setting $setting"
    key=${setting%%=*}
    current=$(awk -F= -v key="$key" '$1 == key {print}' "$mica/build.prop")
    case $current in
        '') printf '\n%s\n' "$setting" >> "$result/build.prop" ;;
        "$setting") ;;
        *) fail "conflicting vendor property $key" ;;
    esac
done
chmod 644 "$result/build.prop" "$result/etc/init/$old_service.rc"
mv -nT -- "$result" "$output"
[[ ! -e $result ]] || fail 'the output already exists'

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

usage() {
    printf 'Usage: %s [--with-keymaster-hidl STOCK_HIDL_4_1 VERIFIED_HIDL_SHA256] STOCK_DEVICEUTILS VERIFIED_SHA256 ANDROID_QTEE_CLIENT NEW_OUTPUT_DIR\n' "${0##*/}" >&2
    exit 64
}
hidl=
if [[ ${1:-} == --with-keymaster-hidl ]]; then
    [[ $# == 7 && $3 =~ ^[0-9a-f]{64}$ ]] || usage
    hidl=$(realpath -e -- "$2")
    hidl_hash=$3
    shift 3
fi
[[ $# == 4 && $2 =~ ^[0-9a-f]{64}$ && ! -e $4 && ! -L $4 ]] || usage
stock=$(realpath -e -- "$1")
native=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
work=$(mktemp -d -- "${output%/*}/uke-qtee-client.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
old=TZCom_getClientEnvObject
new=UkeTz_getClientEnvObject
carrier=libukeqtee-client.so
legacy=libminkdescriptor.so
consumer=libkeymasterdeviceutils.so
hidl_name=android.hardware.keymaster@4.1.so

verify_digest() {
    local digest
    digest=$(sha256sum -- "$1")
    [[ ${digest%% *} == "$2" ]]
}
verify_android_dso() {
    local file=$1 soname=$2
    readelf -h -- "$file" > "$work/header"
    grep -Eq '^  Machine: +AArch64$' "$work/header"
    grep -Eq '^  Type: +DYN' "$work/header"
    [[ $(readelf -d -- "$file" | awk -F'[][]' '/\(SONAME\)/ {print $2}') == "$soname" ]]
    readelf --notes --wide -- "$file" > "$work/notes"
    grep -Eq '^  Android[[:space:]]' "$work/notes"
}
section_geometry() {
    readelf -SW -- "$1" | awk -v section="$2" '
        {for (i = 1; i <= NF; i++) if ($i == section) print $(i+3),$(i+4)}'
}
write_contract() {
    local file=$1 prefix=$2 offset size
    readelf -d -- "$file" | awk -F'[][]' '/\(NEEDED\)/ {print $2}' > "$prefix.needed"
    readelf --dyn-syms --wide -- "$file" | awk '
        NF >= 8 && $1 ~ /^[0-9]+:$/ {
            print $1,$2,$3,$4,$5,$6,$7,$8
        }' | sort > "$prefix.symbols"
    readelf --relocs --wide -- "$file" | awk '
        /R_AARCH64/ {print $1,$3,$4,$5,$6,$7}
        NF == 1 && $1 ~ /^[0-9a-f]{16}$/ {print $1,"RELR"}
    ' | sort > "$prefix.relocations"
    readelf --notes --wide -- "$file" > "$prefix.notes"
    readelf --program-headers --wide -- "$file" > "$prefix.segments"
    read -r offset size < <(section_geometry "$file" .text)
    dd if="$file" skip="$((16#$offset))" count="$((16#$size))" \
        iflag=skip_bytes,count_bytes status=none | sha256sum > "$prefix.text"
}
replace_dynstr() {
    local from=$1 to=$2 relative terminator
    local matches=()
    mapfile -t matches < <(grep -aboF -- "$from" "$work/dynstr")
    (( ${#matches[@]} == 1 && ${#from} == ${#to} ))
    relative=${matches[0]%%:*}
    terminator=$(od -An -tu1 -j "$((relative + ${#from}))" -N1 "$work/dynstr")
    [[ ${terminator// /} == 0 ]]
    printf '%s' "$to" | dd of="$work/result/$consumer" seek="$((16#$table_offset + relative))" \
        oflag=seek_bytes conv=notrunc status=none
}

verify_digest "$stock" "$2"
verify_android_dso "$stock" "$consumer"
verify_android_dso "$native" "$carrier"
if [[ -n $hidl ]]; then
    verify_digest "$hidl" "$hidl_hash"
    verify_android_dso "$hidl" "$hidl_name"
fi
write_contract "$native" "$work/native"
grep -Fxq libminkadaptor.so "$work/native.needed"
grep -Fxq "$legacy" "$work/native.needed"
if grep -Eq 'GLIBC_' "$work/native.symbols" || grep -Fxq libc.so.6 "$work/native.needed"; then
    printf '%s has a glibc reference\n' "$carrier" >&2
    exit 1
fi
grep -Eq " FUNC GLOBAL DEFAULT [0-9]+ $new$" "$work/native.symbols"
for symbol in MinkCom_getRootEnvObject MinkCom_getClientEnvObject; do
    grep -Eq " UND $symbol$" "$work/native.symbols"
done

write_contract "$stock" "$work/before"
[[ $(grep -Fxc "$legacy" "$work/before.needed") == 1 ]]
if grep -Fxq "$carrier" "$work/before.needed"; then
    printf '%s already depends on %s\n' "$consumer" "$carrier" >&2
    exit 1
fi
[[ $(grep -Ec " R_AARCH64_JUMP_SLOT [0-9a-f]+ $old \+ 0$" "$work/before.relocations") == 1 ]]

mkdir "$work/result"
cp -- "$stock" "$work/result/$consumer"
read -r table_offset table_size < <(section_geometry "$stock" .dynstr)
dd if="$stock" skip="$((16#$table_offset))" count="$((16#$table_size))" \
    iflag=skip_bytes,count_bytes status=none > "$work/dynstr"
replace_dynstr "$old" "$new"
replace_dynstr "$legacy" "$carrier"
write_contract "$work/result/$consumer" "$work/after"
awk -v old="$legacy" -v new="$carrier" '{print ($0 == old ? new : $0)}' \
    "$work/before.needed" > "$work/expected.needed"
for contract in symbols relocations; do
    sed "s/ $old\( \|$\)/ $new\1/" "$work/before.$contract" | sort > "$work/expected.$contract"
done
for contract in needed symbols relocations; do
    cmp "$work/expected.$contract" "$work/after.$contract"
done
cmp "$work/before.notes" "$work/after.notes"
cmp "$work/before.segments" "$work/after.segments"
cmp "$work/before.text" "$work/after.text"
verify_digest "$stock" "$2"
verify_android_dso "$work/result/$consumer" "$consumer"
install -m644 "$native" "$work/result/$carrier"
chmod 0644 "$work/result/$consumer"
members=("$consumer" "$carrier")
if [[ -n $hidl ]]; then
    install -m644 "$hidl" "$work/result/$hidl_name"
    verify_digest "$work/result/$hidl_name" "$hidl_hash"
    members+=("$hidl_name")
fi
(cd "$work/result"; sha256sum "${members[@]}" > SHA256SUMS)
mv -nT -- "$work/result" "$output"
[[ ! -e $work/result ]]

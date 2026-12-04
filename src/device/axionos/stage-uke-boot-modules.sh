#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Rebind the pinned AxionOS module gate to a signed Senemos boot module set.
set -Eeuo pipefail
export LC_ALL=C
umask 077
wireless=false
if (( $# >= 6 )) && [[ ${!#} == --activate-native-wireless ]]; then
    wireless=true
    set -- "${@:1:$(( $# - 1 ))}"
fi
turnip=false
if (( $# == 6 )) && [[ $5 == --activate-native-graphics && $6 == --activate-turnip ]]; then
    turnip=true
    set -- "${@:1:5}"
fi
[[ $# == 4 || ( $# == 5 && $5 == --activate-native-graphics ) ]] || {
    printf 'Usage: %s STOCK_VENDOR CORE_RPM COPR_TRUST_DB NEW_OUTPUT [--activate-native-graphics [--activate-turnip] [--activate-native-wireless]]\n' "${0##*/}" >&2
    exit 64
}
[[ $wireless == false || $# == 5 ]]
stock=$(realpath -e -- "$1")
rpm=$(realpath -e -- "$2")
trust=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
[[ -d $stock && -f $rpm && -d $trust && ! -e $output && ! -L $output ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
lock=$here/uke-2.9-20261123/logical-images.json
ota=$(jq -er '.ota_sha256' "$lock")
work=$(mktemp -d -- "${output%/*}/.axion-boot-modules.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
jq -er '.stock_module_gate_files | to_entries[] | [.key,.value] | @tsv' "$lock" > "$work/stock-inputs"
while IFS=$'\t' read -r file digest; do
    [[ -f $stock/$file && $(realpath -e -- "$stock/$file") == "$stock/$file" ]]
    printf '%s  %s\n' "$digest" "$stock/$file" | sha256sum --check --strict --quiet
done < "$work/stock-inputs"

rpmkeys --dbpath "$trust" -Kv "$rpm" > "$work/signatures"
key=2204a661ea630a5303500085538797e72a3e4eca
grep -Eq "^[[:space:]]+Header OpenPGP .+ signature, key fingerprint: $key: OK$" "$work/signatures"
grep -Eq "^[[:space:]]+Legacy OpenPGP .+ signature, key fingerprint: $key: OK$" "$work/signatures"
if grep -Eq 'NOKEY|BAD|NOT OK' "$work/signatures"; then exit 1; fi
read -r name version revision arch < <(rpm --dbpath "$trust" -qp --qf '%{NAME} %{VERSION} %{RELEASE} %{ARCH}\n' "$rpm")
[[ $name == senemos-uke-linux-kernel-mainline-unstable-core && $arch == aarch64 &&
   $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $revision =~ ^[1-9][0-9]*\.fc[0-9]+$ ]]
release=$version-${revision%%.*}-unstable
path=./usr/share/senemos/uke/$release/unified
mkdir "$work/core"
(
    cd "$work/core"
    rpm2cpio "$rpm" | cpio -id --quiet "$path/unified-boot-manifest.json" "$path/axion-boot-modules"
)
artifact=$work/core/${path#./}
helper=$artifact/axion-boot-modules
manifest=$artifact/unified-boot-manifest.json
[[ -f $helper && ! -L $helper && -f $manifest && ! -L $manifest ]] || {
    printf 'The signed core RPM lacks the shared boot module verifier or manifest.\n' >&2
    exit 1
}
read -r boot_digest helper_digest < <(jq -er --arg ota "$ota" --arg release "$release" '
    select(.schema_version == 1 and .architecture == "aarch64" and .release_id == $release and
           .android_bootstrap.release_id == $release and .android_bootstrap.ota_sha256 == $ota and
           .android_bootstrap.profile_id == "axionos-2.9-20261123-uke" and
           (.android_bootstrap.first_stage_module_names | index("zram"))) |
    [.boot.boot_sha256, .android_bootstrap.boot_modules_helper_sha256] |
    select(all(.[]; test("^[a-f0-9]{64}$"))) | @tsv
' "$manifest")
printf '%s  %s\n' "$helper_digest" "$helper" | sha256sum --check --strict --status
readelf -hW "$helper" > "$work/header"
grep -Eq '^[[:space:]]*Machine:[[:space:]]+AArch64$' "$work/header"
grep -Eq '^[[:space:]]*Type:[[:space:]]+(EXEC|DYN) ' "$work/header"
readelf -lW "$helper" > "$work/segments"
if grep -Eq '^[[:space:]]+INTERP([[:space:]]|$)' "$work/segments"; then
    printf 'The AxionOS boot module verifier requires an ELF interpreter.\n' >&2
    exit 1
fi
activation=
wireless_loader=
if "$wireless"; then
    wireless_loader=wpss-registration-v1
    if ! jq -e --arg loader "$wireless_loader" '.android_bootstrap.wireless_loader == $loader' "$manifest" >/dev/null ||
        ! strings -- "$helper" | grep -Fx -- '--load-native-wireless' >/dev/null; then
        printf 'The signed AxionOS boot helper lacks the %s wireless loader.\n' "$wireless_loader" >&2
        exit 1
    fi
fi
if (( $# == 5 )); then
    activation=firmware-readback-v1
    if ! jq -e --arg activation "$activation" '
        .android_bootstrap.native_hardware_loader == $activation
    ' "$manifest" >/dev/null; then
        printf 'The signed AxionOS boot manifest lacks the %s loader capability.\n' "$activation" >&2
        exit 1
    fi
    if ! strings -- "$helper" | grep -Fx -- '--load-native-hardware' >/dev/null; then
        printf 'The signed boot module verifier lacks --load-native-hardware.\n' >&2
        exit 1
    fi
fi
turnip_probe=
if "$turnip"; then
    turnip_probe=readonly-inode-v1
    if ! jq -e --arg probe "$turnip_probe" '.android_bootstrap.turnip_bind_probe == $probe' "$manifest" >/dev/null ||
        ! strings -- "$helper" | grep -Fx -- '--check-turnip-bind' >/dev/null; then
        printf 'The signed AxionOS boot helper lacks the %s Turnip probe.\n' "$turnip_probe" >&2
        exit 1
    fi
fi

result=$work/result
mkdir -p "$result/vendor/"{bin,etc/init/hw,etc/selinux}
# The stock file is an entrypoint of the existing vendor_modprobe domain.
install -m755 "$helper" "$result/vendor/bin/vendor_modprobe.sh"
ready=vendor.senemos.boot_modules.ready
awk -v ready="$ready" '
    $0 == "on early-init && property:ro.vendor.qti.load_dlkm.service=native" {
        if (++native != 1 || getline != 1 || $0 != "    start load_dlkm") exit 1
        next
    }
    $0 == "on early-init && property:ro.vendor.qti.load_dlkm.service=\"\"" {
        if (++stock != 1 || getline != 1 || $0 != "    exec_start gki.modprobe" ||
            getline != 1 || $0 != "    start vendor.modprobe") exit 1
        print "on early-init\n    start vendor.modprobe"
        next
    }
    $0 == "    wait_for_prop vendor.all.modules.ready 1" {
        print "    wait_for_prop " ready " 1"
        wait++
        next
    }
    { print }
    END { if (native != 1 || stock != 1 || wait != 1) exit 1 }
' "$stock/etc/init/hw/init.qti.kernel.rc" > "$result/vendor/etc/init/hw/init.qti.kernel.rc"
loader_init_sha256=
if [[ -n $activation ]]; then
    loader_init=$result/vendor/etc/init/hw/init.qti.kernel.rc
    awk -v wireless="$("$wireless" && printf 1 || printf 0)" \
        -f "$here/render-uke-native-graphics-init.awk" "$loader_init" > "$work/loader.rc"
    mv -- "$work/loader.rc" "$loader_init"
    loader_init_sha256=$(sha256sum < "$loader_init")
fi
awk -v ready="$ready" '
    $0 == "    wait_for_prop vendor.all.modules.ready 1" {
        print "    wait_for_prop " ready " 1"
        wait++
        next
    }
    { print }
    END { if (wait != 1) exit 1 }
' "$stock/etc/init/hw/init.target.rc" > "$result/vendor/etc/init/hw/init.target.rc"
awk -v ready="$ready" '
    $1 == ready { exit 1 }
    $1 == "vendor.all.modules.ready" && $2 == "u:object_r:vendor_modprobe_prop:s0" { found++ }
    { print }
    END {
        if (found != 1) exit 1
        print ready " u:object_r:vendor_modprobe_prop:s0 exact bool"
    }
' "$stock/etc/selinux/vendor_property_contexts" > "$result/vendor/etc/selinux/vendor_property_contexts"
turnip_init_sha256=
if "$turnip"; then
    graphics_rc=etc/init/init.qti.graphics.rc
    printf 'c9d47599ac3278615c2865f993ccdb4bf236a898eff09439c13a75b5b1f7e08a  %s\n' "$stock/$graphics_rc" |
        sha256sum --check --strict --quiet
    awk -f "$here/render-uke-turnip-init.awk" "$stock/$graphics_rc" > "$result/vendor/$graphics_rc"
    turnip_init_sha256=$(sha256sum < "$result/vendor/$graphics_rc")
    printf '%s\n' 'vendor.senemos.turnip.ready u:object_r:vendor_modprobe_prop:s0 exact bool' \
        >> "$result/vendor/etc/selinux/vendor_property_contexts"
fi
jq -n --arg release_id "$release" --arg boot_sha256 "$boot_digest" \
    --arg helper_sha256 "$helper_digest" --arg ready_property "$ready" \
    --arg activation "$activation" --arg loader_init_sha256 "${loader_init_sha256%% *}" \
    --arg turnip_bind_probe "$turnip_probe" --arg turnip_init_sha256 "${turnip_init_sha256%% *}" \
    --arg wireless_loader "$wireless_loader" '
    {$release_id, $boot_sha256, $helper_sha256, $ready_property} |
    if $activation != "" then . + {$activation, $loader_init_sha256} else . end |
    if $turnip_bind_probe != "" then . + {$turnip_bind_probe,$turnip_init_sha256} else . end |
    if $wireless_loader != "" then . + {$wireless_loader} else . end
' > "$result/boot-modules.json"
mv -T --no-clobber "$result" "$output"
[[ ! -e $result ]]

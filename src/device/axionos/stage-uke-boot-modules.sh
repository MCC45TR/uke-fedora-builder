#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Rebind the pinned AxionOS module gate to a signed Senemos boot module set.
set -Eeuo pipefail
export LC_ALL=C
umask 077
here=$(cd -- "$(dirname -- "$0")" && pwd)
source "$here/select-uke-profile.sh"
[[ $# == 4 || ( $# == 5 && $5 == --activate-native-graphics ) ]] || {
    printf 'Usage: %s [--gms] STOCK_VENDOR CORE_RPM COPR_TRUST_DB NEW_OUTPUT [--activate-native-graphics]\n' "${0##*/}" >&2
    exit 64
}
stock=$(realpath -e -- "$1")
rpm=$(realpath -e -- "$2")
trust=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
[[ -d $stock && -f $rpm && -d $trust && ! -e $output && ! -L $output ]]
lock=$profile/logical-images.json
ota=$(jq -er "$identity" "$lock")
work=$(mktemp -d -- "${output%/*}/.axion-boot-modules.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
jq -er '.stock_module_gate_files | to_entries[] | [.key,.value] | @tsv' "$lock" > "$work/stock-inputs"
while IFS=$'\t' read -r file digest; do
    [[ -f $stock/$file && $(realpath -e -- "$stock/$file") == "$stock/$file" ]]
    printf '%s  %s\n' "$digest" "$stock/$file" | sha256sum --check --strict --quiet
done < "$work/stock-inputs"

if (( ${#profile_args[@]} )); then
    [[ $# == 4 ]]
    cp --reflink=auto -- "$rpm" "$work/core.rpm"
    rpm=$work/core.rpm
fi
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
if (( ${#profile_args[@]} )); then
    path=./usr/lib/senemos/kernel-updates/$release/shared-signing-input
fi
paths=("$path/unified-boot-manifest.json" "$path/axion-boot-modules")
if (( ${#profile_args[@]} )); then
    alias_dir=./usr/share/senemos/uke/$release/unified
    paths+=("$alias_dir/unified-boot-manifest.json" "$alias_dir/axion-boot-modules")
fi
mkdir "$work/core"
(
    cd "$work/core"
    rpm2cpio "$rpm" | cpio -id --quiet "${paths[@]}"
)
artifact=$work/core/${path#./}
helper=$artifact/axion-boot-modules
manifest=$artifact/unified-boot-manifest.json
[[ -f $helper && ! -L $helper && -f $manifest && ! -L $manifest ]] || {
    printf 'The signed core RPM lacks the shared boot module verifier or manifest.\n' >&2
    exit 1
}
if (( ${#profile_args[@]} )); then
    # RPM may store the bytes on the last member of a hard-link group.
    for file in unified-boot-manifest.json axion-boot-modules; do
        other=$work/core/${alias_dir#./}/$file
        [[ -f $other && ! -L $other && -s $artifact/$file ]]
        cmp -- "$artifact/$file" "$other"
    done
fi
read -r boot_digest helper_digest < <(jq -ser --arg rom "$ota" --arg release "$release" \
    --slurpfile stock "$lock" -f "$here/boot-module-identity.jq" "$manifest")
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
    awk -f "$here/render-uke-native-graphics-init.awk" "$loader_init" > "$work/loader.rc"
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
child=
if (( ${#profile_args[@]} )); then
    child=$(jq -er .android_bootstrap.vbmeta_system_sha256 "$manifest")
fi
jq -n --arg child "$child" --arg release_id "$release" --arg boot_sha256 "$boot_digest" \
    --arg helper_sha256 "$helper_digest" --arg ready_property "$ready" \
    --arg activation "$activation" --arg loader_init_sha256 "${loader_init_sha256%% *}" '
    {$release_id, $boot_sha256, $helper_sha256, $ready_property} |
    if $child != "" then . + {vbmeta_system_sha256:$child} else . end |
    if $activation != "" then . + {$activation, $loader_init_sha256} else . end
' > "$result/boot-modules.json"
mv -T --no-clobber "$result" "$output"
[[ ! -e $result ]]

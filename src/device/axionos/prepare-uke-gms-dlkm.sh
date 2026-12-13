#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host-only December module staging. Nothing is activated in init or on a device.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077
check=false
if [[ ${1:-} == --check-only ]]; then check=true; shift; fi
if [[ $check == true && $# != 5 || $check == false && $# != 6 ]]; then
    echo "Usage: ${0##*/} [--check-only] STOCK_DIR CORE_RPM VERIFIED_AUDIT AUDIT_SHA256 VERITYSETUP [NEW_OUTPUT]" >&2
    exit 2
fi
fail() { printf 'Axion GMS DLKM failed at %s\n' "$1" >&2; exit 1; }
here=$(cd -- "$(dirname -- "$0")" && pwd)
stock=$(realpath -e -- "$1")
core=$(realpath -e -- "$2")
audit=$(realpath -e -- "$3")
verity=$(realpath -e -- "$5")
[[ -d $stock && -f $core && -d $audit && $4 =~ ^[0-9a-f]{64}$ && -x $verity ]] || fail inputs
if "$check"; then
    base=${TMPDIR:-/tmp}
else
    [[ ! -e $6 && ! -L $6 ]] || fail output
    out=$(realpath -m -- "$6")
    base=${out%/*}
fi
read -r block free < <(stat -f -c '%S %a' "$base")
((block * free >= 2147483648)) || fail space
work=$(mktemp -d -- "$base/.gms-dlkm.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd "$work"
mkdir result rpm
digest() { sha256sum < "$1" | cut -d ' ' -f1; }
profile=$here/uke-2.9-20261208-gms
lock=$profile/late-modules.json
platform=$profile/logical-images.json
rom=$(jq -er .fastboot_sha256 "$platform")
epoch=$(jq -er .filesystem_epoch "$platform")
jq -se --arg rom "$rom" '
    length==1 and (.[0]|.schema_version==1 and .profile_id=="axionos-2.9-20261208-gms-uke"
    and .fastboot_sha256==$rom and $rom=="2a521ffc838593889fc4eaa46e4e8a13a17d99402d60461dd308b06006cc116a"
    and ([.vendor_dlkm.modules[],.system_dlkm.modules[]]|map(gsub("-";"_")) as $m |
       length==($m|unique|length) and all(.[];test("^[A-Za-z0-9_][A-Za-z0-9_-]{0,54}$"))))
' "$lock" > /dev/null
cp -- "$audit"/{audit.json,modules.tsv} .
[[ $(digest audit.json) == "$4" && $(digest modules.tsv) == "$(jq -er .modules_tsv_sha256 audit.json)" ]] || fail audit
read -r release core_sha inventory cert < <(jq -ser '
    select(length==1)|.[0]|select(.schema_version==1 and .scope=="offline-core-module-signatures" and
      (.release_id|test("^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-unstable$")) and
      all(.core_sha256,.module_inventory_sha256,.module_certificate_sha256;test("^[a-f0-9]{64}$")))|
    [.release_id,.core_sha256,.module_inventory_sha256,.module_certificate_sha256]|@tsv' audit.json)
cp --reflink=auto -- "$core" core.rpm
[[ $(digest core.rpm) == "$core_sha" ]] || fail core
prefix=usr/lib/modules/$release
alias_dir=usr/share/senemos/uke/$release/unified
shared=usr/lib/senemos/kernel-updates/$release/shared-signing-input
members=("./$prefix/modules.alias" "./$prefix/modules.softdep")
if ! "$check"; then
    for dir in "$alias_dir" "$shared"; do
        members+=("./$dir/unified-boot-manifest.json" "./$dir/axion-boot-modules")
    done
fi
parts=(system_dlkm vendor_dlkm)
for part in "${parts[@]}"; do
    mkdir -p "$part/flat"
    jq -er --arg p "$part" '.[$p].modules[] + ".ko"' "$lock" > "$part/flat/modules.load"
    awk -F '\t' -v dep="$part/flat/modules.dep" '
        function name(path) {sub(/^.*\//,"",path); sub(/[.]zst$/,"",path); return path}
        NR==FNR {want[$1]=FNR; next}
        name($1) in want {
            n=name($1)
            if (seen[n]++ || $1!~/^kernel\/([A-Za-z0-9_+-]+\/)*[A-Za-z0-9_+-]+[.]ko[.]zst$/) exit 1
            print $1, $2, n
            printf "%s:",n > dep
            for(i=3;i<=NF;i++) {
                d=name($i)
                if(!(d in want) || want[d]>=want[n]) exit 1
                printf " %s",d > dep
            }
            print "" > dep
        }
        END{if(length(seen)!=length(want) || !length(want))exit 1}
    ' "$part/flat/modules.load" modules.tsv > "$part/members" || fail dependency
    while read -r path _; do members+=("./$prefix/$path"); done < "$part/members"
done
(cd rpm; rpm2cpio ../core.rpm | cpio -idm --quiet --no-absolute-filenames --no-preserve-owner "${members[@]}")
if ! "$check"; then
    for file in unified-boot-manifest.json axion-boot-modules; do
        [[ -s rpm/$shared/$file && -s rpm/$alias_dir/$file ]] || fail shared
        cmp -- "rpm/$shared/$file" "rpm/$alias_dir/$file"
    done
    manifest=rpm/$shared/unified-boot-manifest.json
    read -r boot helper < <(jq -ser --arg release "$release" --arg rom "$rom" --slurpfile stock "$platform" \
        -f "$here/boot-module-identity.jq" "$manifest")
    [[ $(digest "rpm/$shared/axion-boot-modules") == "$helper" ]] || fail helper
    jq -e --arg inv "$inventory" --arg cert "$cert" --slurpfile late "$lock" '
        .module_inventory_sha256==$inv and .module_certificate_sha256==$cert and
        (.android_bootstrap.first_stage_module_names as $early |
         ($early|index("system_heap"))!=null and
         ([$late[0].system_dlkm.modules[],$late[0].vendor_dlkm.modules[]]|map(gsub("-";"_"))|
          all(.[]; . as $n | ($early|index($n))==null)))
    ' "$manifest" > /dev/null || fail overlap
fi
source "$here/refresh-uke-axion-verity.sh"
source "$here/write-uke-gms-dlkm.sh"
for part in "${parts[@]}"; do
    while read -r path hash name; do
        file=rpm/$prefix/$path
        [[ -f $file && ! -L $file && $(digest "$file") == "$hash" ]] || fail module
        target=$part/flat/$name
        zstd -qdc -- "$file" > "$target"
        magic=$(modinfo -F vermagic "$target")
        [[ ${magic%% *} == "$release" && $(modinfo -F name "$target") == "$(tr - _ <<< "${name%.ko}")" &&
           $(modinfo -F sig_hashalgo "$target") == sha256 ]] || fail abi
        readelf -hW "$target" | grep -E 'Machine: +AArch64$' >/dev/null
    done < "$part/members"
    awk 'NR==FNR {sub(/[.]ko$/,"");gsub(/-/,"_");n[$0]=1;next}
        $1=="alias" && $3 in n {print}' "$part/flat/modules.load" "rpm/$prefix/modules.alias" > "$part/flat/modules.alias"
    awk 'NR==FNR {sub(/[.]ko$/,"");gsub(/-/,"_");n[$0]=1;next}
        $1=="softdep" && $2 in n {exit 1}' "$part/flat/modules.load" "rpm/$prefix/modules.softdep" || fail softdep
    : > "$part/flat/modules.softdep"
    (cd "$part/flat"; sha256sum -- *.ko > modules.sha256)
    (cd "$part"; write_dlkm "$part")
done
if "$check"; then
    printf '%s\n' 'Offline module and filesystem checks passed. No boot cohort admitted or images exported.'
else
    jq -ns --arg release "$release" --arg core "$core_sha" --arg audit "$4" --arg boot "$boot" \
        --arg inv "$inventory" --arg cert "$cert" --arg rom "$rom" --arg profile "$(digest "$lock")" '
        {schema_version:1,profile_id:"axionos-2.9-20261208-gms-uke",fastboot_sha256:$rom,
         activation:"staged",release_id:$release,core_sha256:$core,audit_sha256:$audit,
         boot_sha256:$boot,module_inventory_sha256:$inv,module_certificate_sha256:$cert,
         profile_sha256:$profile,images:add}' system_dlkm/receipt vendor_dlkm/receipt > result/dlkm.json
    (cd result; sha256sum -- *.img dlkm.json > SHA256SUMS)
    mv -T --no-clobber -- result "$out"
    [[ ! -e result ]]
fi

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Keep the ROM's libperfmgr ADPF controller. Only address nodes on the mainline path.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 2 ]] || exit 64
here=$(cd -- "$(dirname -- "$0")" && pwd)
root=$(realpath -e -- "$1")
out=$(realpath -m -- "$2")
[[ -d $root && ! -e $out && ! -L $out ]]
lock=$here/uke-2.9-20261208-gms/services.sha256
while read -r digest path; do
    [[ -f $root/$path && $(realpath -e -- "$root/$path") == "$root/$path" ]]
done < "$lock"
(cd "$root"; sha256sum --check --strict --quiet "$lock")
# The product already enables ART UFFD GC. Never append a duplicate ro.* setting.
grep -Fxq ro.dalvik.vm.enable_uffd_gc=true "$root/product/etc/build.prop"
v=$root/vendor
grep -Fxq debug.hwui.use_hint_manager=true "$v/build.prop"
grep -Fxq persist.sys.fuse.passthrough.enable=true "$v/build.prop"
grep -Fq 'functions/midi.gs5 ' "$v/etc/init/hw/init.qcom.usb.rc"
grep -Fq '<fqname>IPower/default</fqname>' "$v/etc/vintf/manifest/android.hardware.power-service.lineage.xml"
temp=$(mktemp -d -- "${out}.XXXXXXXX")
trap 'find "$temp" -depth -delete' EXIT
mkdir -p "$temp/result/vendor/etc"
file=$temp/result/vendor/etc/powerhint.json
# Firmware owns low-power entry. Retain the stock, timed camera latency
# request and framework rendering property. No synthetic CPU/GPU OPPs.
jq -e '
    .Nodes |= map(select(
        (.Name=="devCpuDmaLatency" and .Path=="/dev/cpu_dma_latency" and .HoldFd==true) or
        (.Name=="PowerHALRenderingState" and .Type=="Property" and .Path=="vendor.powerhal.rendering"))) |
    .Actions |= map(select(
        (.PowerHint=="CAMERA_LAUNCH" and .Node=="devCpuDmaLatency" and .Duration==1000) or
        (.PowerHint=="EXPENSIVE_RENDERING" and .Node=="PowerHALRenderingState"))) |
    select((.Nodes | length)==2 and (.Actions | length)==2 and
        (.AdpfConfig|length)==1 and .AdpfConfig[0].UclampMin_On==true and
        .AdpfConfig[0].Name=="ADPF_DEFAULT" and
        .AdpfConfig[0].UclampMin_Low>=0 and .AdpfConfig[0].UclampMin_High<=1024)
' "$v/etc/powerhint.json" > "$file"
jq -e --slurpfile original "$v/etc/powerhint.json" '
    .Nodes as $nodes |
    .AdpfConfig==$original[0].AdpfConfig and
    ([.Nodes[].Name]|sort)==([.Actions[].Node] | sort) and
    all(.Actions[]; . as $a |
      any($nodes[]; .Name==$a.Node and (.Values|index($a.Value))!=null))
' "$file" >/dev/null
chmod 0644 "$file"
(cd "$temp/result"; sha256sum vendor/etc/powerhint.json > SHA256SUMS)
mv -T --no-clobber "$temp/result" "$out"
[[ ! -e $temp/result ]]

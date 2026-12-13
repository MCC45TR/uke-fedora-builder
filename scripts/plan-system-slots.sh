#!/usr/bin/env bash
# Capacity study only. This tool accepts numbers and never opens block devices.
set -Eeuo pipefail
[[ $# == 5 ]] || {
    echo "Usage: $0 SUPER_BYTES LP_OVERHEAD_BYTES ROOT_USED_BYTES UPDATE_PEAK_EXTRA_BYTES RESERVE_BYTES" >&2
    exit 2
}
for n in "$@"; do [[ $n =~ ^[1-9][0-9]{0,11}$ ]] || exit 2; done
(( $1 > $2 )) || exit 2
alignment=1048576
# Align down before multiplying, leaving any remainder outside both slots.
# shellcheck disable=SC2017
slot=$(( ($1 - $2) / (2 * alignment) * alignment ))
free=$(( slot - $3 - $4 - $5 ))
jq -n --argjson super "$1" --argjson metadata "$2" --argjson slot "$slot" --argjson free "$free" \
    --argjson root "$3" --argjson extra "$4" --argjson reserve "$5" '
    {profile:"sbab",release:"rawhide",filesystem:"ext4",super_bytes:$super,lp_overhead_bytes:$metadata,
     system_a_bytes:$slot,system_b_bytes:$slot,root_used_bytes:$root,update_extra_bytes:$extra,
     reserve_bytes:$reserve,headroom_bytes:$free,space_fits:($free>=0),swap:"zram",
     requires_independent_rescue:true,installation_enabled:false,physical_tested:false}'
((free >= 0))

#!/usr/bin/env bash
set -Eeuo pipefail
plan=$(dirname "$0")/../scripts/plan-system-slots.sh
m=1048576
# Historical KDE usage and synthetic LP/transaction budgets.
inputs=(11274289152 "$((2*m))" "$((4283*m))")
bash "$plan" "${inputs[@]}" "$((512*m))" "$((580*m))" |
    jq -e '.space_fits and .headroom_bytes==0 and .system_a_bytes==.system_b_bytes and
           .system_a_bytes==5375*1048576 and .requires_independent_rescue and (.installation_enabled|not)'
if bash "$plan" "${inputs[@]}" "$((512*m+1))" "$((580*m))" >/dev/null; then exit 1; fi
if bash "$plan" /dev/sda 1 1 1 1 >/dev/null; then exit 1; fi

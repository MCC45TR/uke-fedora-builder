#!/usr/bin/env bash
# Capture bounded worker diagnostics while Soong generates the product graph.
set -Eeuo pipefail
export LC_ALL=C

[[ $# == 3 && $1 =~ ^[1-9][0-9]*$ && $2 == /* && $3 =~ ^[1-9][0-9]*$ ]]
graph=$1
binary=$2
interval=$3
pause=
trap 'if [[ -n $pause ]]; then kill "$pause" 2>/dev/null || true; fi; exit 0' TERM INT

while kill -0 "$graph" 2>/dev/null; do
    timestamp=$(date -u +'%FT%TZ')
    available=$(awk '
        /^MemTotal:/ { printf " total_kib=%s", $2 }
        /^MemAvailable:/ { printf " available_kib=%s", $2 }
        /^SwapFree:/ { printf " swap_free_kib=%s", $2 }
    ' /proc/meminfo)
    printf 'AxionOS graph sample %s%s\n' "$timestamp" "$available"
    while IFS= read -r process; do
        [[ $(readlink "/proc/$process/exe" 2>/dev/null || true) == "$binary" ]] || continue
        if sample=$(ps -p "$process" -o pid=,stat=,rss=,time=,maj_flt=); then
            read -r pid state resident cpu_time faults <<< "$sample"
            printf 'AxionOS soong_build (pid state rss_KiB cpu_time): %s %s %s %s\n' \
                "$pid" "$state" "$resident" "$cpu_time"
            swapped=$(awk '/^VmSwap:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)
            if [[ $swapped =~ ^[0-9]+$ ]]; then
                printf 'AxionOS soong_build memory pid=%s swap_kib=%s major_faults=%s\n' \
                    "$pid" "$swapped" "$faults"
            fi
            group=$(awk -F: '$1 == "0" && NF == 3 { print $3 }' "/proc/$process/cgroup" 2>/dev/null || true)
            if [[ $group == /* && /$group/ != */../* ]]; then
                root=/sys/fs/cgroup${group%/}
                if [[ -r $root/memory.current && -r $root/memory.max ]] &&
                    IFS= read -r usage < "$root/memory.current" && IFS= read -r cap < "$root/memory.max"; then
                    printf 'AxionOS soong_build cgroup memory_bytes=%s limit_bytes=%s\n' "$usage" "$cap"
                fi
                # The file counter includes shmem, so report both without summing them.
                breakdown=$(awk '
                    $2 ~ /^[0-9]+$/ && $1 ~ /^(anon|file|shmem|kernel|swapcached)$/ {
                        printf " %s_bytes=%s", $1, $2
                    }
                    $2 ~ /^[0-9]+$/ && $1 == "pgmajfault" { printf " major_faults=%s", $2 }
                ' "$root/memory.stat" 2>/dev/null || true)
                if [[ -r $root/memory.swap.current ]] && IFS= read -r swap < "$root/memory.swap.current" &&
                    [[ $swap =~ ^[0-9]+$ ]]; then
                    breakdown+=" swap_bytes=$swap"
                fi
                if [[ -n $breakdown ]]; then
                    printf 'AxionOS soong_build cgroup memory_breakdown pid=%s%s\n' "$pid" "$breakdown"
                fi
                for pressure in memory io; do
                    total=$(awk '
                        $1 == "some" || $1 == "full" {
                            for (i = 2; i <= NF; i++) {
                                if ($i ~ /^total=[0-9]+$/) {
                                    sub(/^total=/, "", $i)
                                    printf " %s_us=%s", $1, $i
                                }
                            }
                        }
                    ' "$root/$pressure.pressure" 2>/dev/null || true)
                    if [[ -n $total ]]; then
                        printf 'AxionOS soong_build cgroup %s_pressure pid=%s%s\n' "$pressure" "$pid" "$total"
                    fi
                done
            fi
        fi
    done < <(pgrep -x soong_build || true)
    sleep "$interval" &
    pause=$!
    wait "$pause"
    pause=
done

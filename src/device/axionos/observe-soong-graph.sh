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
        if sample=$(ps -p "$process" -o pid=,stat=,rss=,time=); then
            printf 'AxionOS soong_build (pid state rss_KiB cpu_time): %s\n' "$sample"
            group=$(awk -F: '$1 == "0" && NF == 3 { print $3 }' "/proc/$process/cgroup" 2>/dev/null || true)
            if [[ $group == /* && /$group/ != */../* ]]; then
                root=/sys/fs/cgroup${group%/}
                if [[ -r $root/memory.current && -r $root/memory.max ]] &&
                    IFS= read -r usage < "$root/memory.current" && IFS= read -r cap < "$root/memory.max"; then
                    printf 'AxionOS soong_build cgroup memory_bytes=%s limit_bytes=%s\n' "$usage" "$cap"
                fi
            fi
        fi
    done < <(pgrep -x soong_build || true)
    sleep "$interval" &
    pause=$!
    wait "$pause"
    pause=
done

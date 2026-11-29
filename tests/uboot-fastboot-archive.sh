#!/usr/bin/env bash
# Run the complete archive through Fastboot against the loopback protocol peer.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 2 && -f $1 && ! -e $2 ]]
archive=$(realpath "$1")
receipt=$(realpath -m "$2")
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d "${receipt%/*}/.fastboot-archive.XXXXXXXX")
server=''
cleanup() {
    local status=$?
    if [[ -n $server ]]; then kill "$server" 2>/dev/null || :; wait "$server" 2>/dev/null || :; fi
    if ((status != 0)); then
        for log in "$work/"*.log; do [[ ! -f $log ]] || tail -n 40 "$log" >&2; done
    fi
    find "$work" -depth -delete
}
trap cleanup EXIT
printf '268435456\n' > "$work/max-download"
printf '["super","userdata","dtbo_a","boot_a"]\n' > "$work/allowed.json"
jq -n '{
    product:"uke",unlocked:"yes","is-userspace":"no","current-slot":"a","slot-count":"2",
    "snapshot-update-status":"none","version-bootloader":"fixture","version-baseband":"fixture",
    serialno:"FIXTURE","max-download-size":"0x10000000",
    "has-slot:boot":"yes","has-slot:dtbo":"yes","has-slot:super":"no","has-slot:userdata":"no",
    "partition-size:boot_a":" 0x06000000","partition-size:dtbo_a":" 0x01800000",
    "partition-size:super":" 0x00000002A0000000","partition-size:userdata":" 0x00000073D7700000"
}' > "$work/vars.json"
for _ in {1..10}; do
    port=$((30000 + RANDOM % 20000))
    socat -T120 "TCP4-LISTEN:$port,bind=127.0.0.1,nodelay" \
        "EXEC:bash $repo/tests/fastboot-tcp-peer.sh $work" > "$work/server.log" 2>&1 &
    server=$!
    sleep 0.1
    if kill -0 "$server" 2>/dev/null; then break; fi
    wait "$server" || :
    server=''
done
[[ -n $server ]]
timeout --kill-after=2s 720s fastboot -s "tcp:127.0.0.1:$port" update "$archive" > "$work/client.log" 2>&1
grep -Fq 'extracting super_empty.img' "$work/client.log"
grep -Ev '^(getvar:|download:)' "$work/commands.txt" | uniq > "$work/mutations.txt"
printf 'set_active:a\nflash:super\nflash:userdata\nflash:dtbo_a\nflash:boot_a\nreboot\n' |
    cmp - "$work/mutations.txt"
grep -Fxq 'super 11274289152' "$work/accepted.txt"
grep -Fxq 'userdata 8589934592' "$work/accepted.txt"
grep -Fxq 'boot_a 96079872' "$work/accepted.txt"
expected=$(unzip -p "$archive" manifest.json |
    jq -er 'select(.boot_sha256==.images["boot.img"].sha256) | .boot_sha256')
actual=$(sha256sum < "$work/download.bin")
[[ ${actual%% *} == "$expected" ]]
printf '%s\n' 'Complete ZIP passed Fastboot update on the POCO Pad X1 512 GB loopback peer.' \
    'Selected slot A, accepted super, userdata, DTBO and the exact U-Boot boot payload.' \
    'Observed automatic reboot and no other mutation.' > "$receipt"
cat "$receipt"

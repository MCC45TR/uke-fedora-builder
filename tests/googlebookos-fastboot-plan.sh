#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
server=''
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n $server ]]; then kill "$server" 2>/dev/null || :; wait "$server" 2>/dev/null || :; fi
    if ((status)) && [[ -f ${case_dir:-$work}/client.log ]]; then tail -30 "$case_dir/client.log" >&2; fi
    find "$work" -depth -delete
    exit "$status"
}
trap cleanup EXIT

cat > "$work/geometry.json" <<'JSON'
{"product":"uke","partitions":{"super":11274289152,"boot_a":100663296,"boot_b":100663296,
  "init_boot_a":8388608,"init_boot_b":8388608,"vendor_boot_a":100663296,"vendor_boot_b":100663296,
  "dtbo_a":25165824,"dtbo_b":25165824,"vbmeta_a":131072,"vbmeta_b":131072}}
JSON
bash "$root/src/image/googlebookos-fastboot-plan.sh" "$work/geometry.json" "$work/plan"
jq -e '.shared_super_replacement and (.archive_created|not)' "$work/plan/fastboot-plan.json" >/dev/null
jq '.ordered_flash_destinations' "$work/plan/fastboot-plan.json" > "$work/allowed.json"
jq -r '.[]' "$work/allowed.json" > "$work/expected.txt"
printf '%s\n' super vendor_boot_a vendor_boot_b init_boot_a init_boot_b dtbo_a dtbo_b \
    boot_a boot_b vbmeta_a vbmeta_b | cmp - "$work/expected.txt"
for part in super boot init_boot vendor_boot dtbo vbmeta; do
    printf '%s synthetic fixture\n' "$part" > "$work/plan/$part.img"
    truncate -s4096 "$work/plan/$part.img"
done
(cd "$work/plan"; zip -q "$work/synthetic.zip" android-info.txt fastboot-info.txt ./*.img)
jq -n '{product:"uke","is-userspace":"no","slot-count":"2","current-slot":"a",
    "version-bootloader":"synthetic","version-baseband":"synthetic",serialno:"SYNTHETIC",
    "snapshot-update-status":"none","max-download-size":"0x00100000"}' > "$work/vars.json"
while IFS=$'\t' read -r target bytes; do
    printf -v size '0x%x' "$bytes"
    jq --arg target "$target" --arg size "$size" '. + {("partition-size:"+$target):$size,
        ("has-slot:"+$target):"no",("is-logical:"+$target):"no"}' "$work/vars.json" > "$work/next.json"
    mv "$work/next.json" "$work/vars.json"
done < <(jq -r '.partitions|to_entries[]|[.key,.value]|@tsv' "$work/geometry.json")

run_case() {
    local result=$1 port status=0
    case_dir=$(mktemp -d "$work/case.XXXXXXXX")
    cp "$work/allowed.json" "$case_dir/allowed.json"
    cat > "$case_dir/vars.json"
    : > "$case_dir/commands.txt"
    for _ in {1..10}; do
        port=$((30000 + RANDOM % 20000))
        socat -T8 "TCP4-LISTEN:$port,bind=127.0.0.1,nodelay" \
            "EXEC:bash $root/tests/fastboot-tcp-peer.sh $case_dir" > "$case_dir/server.log" 2>&1 &
        server=$!
        sleep 0.1
        if kill -0 "$server" 2>/dev/null; then break; fi
        wait "$server" || :
        server=''
    done
    [[ -n $server ]]
    timeout --kill-after=2s 15s fastboot -s "tcp:127.0.0.1:$port" update "$work/synthetic.zip" \
        > "$case_dir/client.log" 2>&1 || status=$?
    kill "$server" 2>/dev/null || :
    wait "$server" 2>/dev/null || :
    server=''
    if [[ $result == success ]]; then
        [[ $status == 0 ]]
        sed -n 's/^flash://p' "$case_dir/commands.txt" | cmp - "$work/expected.txt"
        [[ $(grep -c '^set_active:[ab]$' "$case_dir/commands.txt") == 1 &&
           $(grep -c '^reboot$' "$case_dir/commands.txt") == 1 ]]
    else
        [[ $status != 0 && $status != 124 && $status != 137 ]]
        grep -q 'requirements not met' "$case_dir/client.log"
        ! grep -qv '^getvar:' "$case_dir/commands.txt"
    fi
}
run_case success < "$work/vars.json"
run_case success < <(jq '."current-slot"="b"' "$work/vars.json")
run_case refused < <(jq '."partition-size:init_boot_b"="0x00100000"' "$work/vars.json")
run_case refused < <(jq '."snapshot-update-status"="merging"' "$work/vars.json")
printf 'GooglebookOS physical plan accepted by fastboot for both mock slots. Capacity and snapshot refusals precede writes.\n'

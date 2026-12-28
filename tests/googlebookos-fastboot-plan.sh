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
# Reject the whole plan before the first requirement is published.
for invalid in '.product = "other"' 'del(.partitions.boot_b)' '.partitions.extra = 4096' \
        '.partitions.boot_a = 0' '.partitions.boot_a = 0.5' '.partitions.boot_a = "4096"' \
        '.partitions.boot_a = 2199023255553' '., .'; do
    jq "$invalid" "$work/geometry.json" > "$work/invalid.json"
    if bash "$root/src/image/googlebookos-fastboot-plan.sh" "$work/invalid.json" "$work/refused"; then
        echo "Invalid geometry was accepted ($invalid)" >&2
        exit 1
    fi
    [[ ! -e $work/refused ]]
done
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
archive=$work/synthetic.zip
(cd "$work/plan"; zip -q "$archive" android-info.txt fastboot-info.txt ./*.img)
jq -n '{product:"uke","is-userspace":"no","slot-count":"2","current-slot":"a",
    "version-bootloader":"synthetic","version-baseband":"synthetic",serialno:"SYNTHETIC",
    "snapshot-update-status":"none","max-download-size":"0x00100000"}' > "$work/vars.json"
while IFS=$'\t' read -r target bytes; do
    printf -v size '0x%x' "$bytes"
    jq --arg target "$target" --arg size "$size" '. + {("partition-size:"+$target):$size,
        ("has-slot:"+$target):"no",("is-logical:"+$target):"no"}' "$work/vars.json" > "$work/next.json"
    mv "$work/next.json" "$work/vars.json"
done < <(jq -r '.partitions|to_entries[]|[.key,.value]|@tsv' "$work/geometry.json")

start_peer() {
    local options=${1:-}
    case_dir=$(mktemp -d "$work/case.XXXXXXXX")
    cp "$work/allowed.json" "$case_dir/allowed.json"
    cat > "$case_dir/vars.json"
    : > "$case_dir/commands.txt"
    for _ in {1..10}; do
        port=$((30000 + RANDOM % 20000))
        socat -T8 "TCP4-LISTEN:$port,bind=127.0.0.1,nodelay$options" \
            "EXEC:bash $root/tests/fastboot-tcp-peer.sh $case_dir" > "$case_dir/server.log" 2>&1 &
        server=$!
        sleep 0.1
        if kill -0 "$server" 2>/dev/null; then break; fi
        wait "$server" || :
        server=''
    done
    [[ -n $server ]]
}

stop_peer() {
    kill "$server" 2>/dev/null || :
    wait "$server" 2>/dev/null || :
    server=''
}

run_case() {
    local result=$1 port status=0
    start_peer
    timeout --kill-after=2s 15s fastboot -s "tcp:127.0.0.1:$port" update "$archive" \
        > "$case_dir/client.log" 2>&1 || status=$?
    stop_peer
    if [[ $result == success ]]; then
        [[ $status == 0 ]]
        sed -n 's/^flash://p' "$case_dir/commands.txt" | cmp - "$work/expected.txt"
        [[ $(grep -c '^set_active:[ab]$' "$case_dir/commands.txt") == 1 &&
           $(grep -c '^reboot$' "$case_dir/commands.txt") == 1 ]]
    else
        [[ $status != 0 && $status != 124 && $status != 137 ]]
        grep -q 'requirements not met' "$case_dir/client.log"
        awk '!/^getvar:/ {exit 1} END {if (!NR) exit 1}' "$case_dir/commands.txt"
    fi
}
run_case success < "$work/vars.json"
run_case success < <(jq '."current-slot"="b"' "$work/vars.json")
run_case refused < <(jq '."partition-size:init_boot_b"="0x00100000"' "$work/vars.json")
run_case refused < <(jq '."snapshot-update-status"="merging"' "$work/vars.json")

jq '.partitions += {metadata:16777216,userdata:497535680512}' "$work/geometry.json" > "$work/replacement-geometry.json"
if bash "$root/src/image/googlebookos-fastboot-plan.sh" --replace-fedora "$work/geometry.json" "$work/invalid-plan"; then
    exit 1
fi
[[ ! -e $work/invalid-plan ]]
bash "$root/src/image/googlebookos-fastboot-plan.sh" --replace-fedora "$work/replacement-geometry.json" "$work/replacement"
jq -e '.install_mode == "replace_fedora" and .userdata_policy == "fresh_encrypted_format" and
    .metadata_policy == "fresh_ext4"' "$work/replacement/fastboot-plan.json" >/dev/null
jq '.ordered_flash_destinations' "$work/replacement/fastboot-plan.json" > "$work/allowed.json"
printf '%s\n' metadata userdata >> "$work/expected.txt"
jq -r '.[]' "$work/allowed.json" | cmp - "$work/expected.txt"
bash "$root/src/image/build-googlebookos-replacement-data.sh" "$work/replacement-geometry.json" "$work/data"
(cd -- "$work/data"; sha256sum -c --strict SHA256SUMS)
[[ $(stat -c %s "$work/data/metadata.img") == 16777216 ]]
[[ $(stat -c %s "$work/data/userdata.img") == 1048576 ]]
cmp -n 1048576 -- "$work/data/userdata.img" /dev/zero

# The loopback peer admits one MiB per download. Check the large metadata
# filesystem above and use a small protocol fixture for that command here.
cp -- "$work/plan/"*.img "$work/data/userdata.img" "$work/replacement/"
truncate -s 4096 "$work/replacement/metadata.img"
archive=$work/replacement.zip
(cd "$work/replacement"; zip -q "$archive" android-info.txt fastboot-info.txt ./*.img)
jq '. + {"partition-size:metadata":"0x1000000","partition-size:userdata":"0x73d7700000",
    "has-slot:metadata":"no","has-slot:userdata":"no","is-logical:metadata":"no","is-logical:userdata":"no"}' \
    "$work/vars.json" > "$work/replacement-vars.json"
run_case success < "$work/replacement-vars.json"
run_case success < <(jq '."current-slot"="b"' "$work/replacement-vars.json")
run_case refused < <(jq 'del(."partition-size:metadata")' "$work/replacement-vars.json")
run_case refused < <(jq '."partition-size:userdata"="0x4000000000"' "$work/replacement-vars.json")
run_case refused < <(jq '."snapshot-update-status"="merging"' "$work/replacement-vars.json")

measure_case() {
    local expected=$1 port status=0
    start_peer ',reuseaddr,fork'
    bash "$root/src/device/measure-googlebookos-fastboot.sh" "tcp:127.0.0.1:$port" \
        > "$case_dir/geometry.json" 2> "$case_dir/client.log" || status=$?
    stop_peer
    awk '!/^getvar:/ {exit 1} END {if (!NR) exit 1}' "$case_dir/commands.txt"
    if [[ $expected == success ]]; then
        [[ $status == 0 ]]
        jq -e --slurpfile expected "$work/replacement-geometry.json" '
            .source=="bootloader-fastboot" and .product=="uke" and .current_slot=="b" and
            .partitions==$expected[0].partitions and (has("serial")|not)' "$case_dir/geometry.json" >/dev/null
        [[ $(grep -c '^getvar:partition-size:' "$case_dir/commands.txt") == 13 ]]
        bash "$root/src/image/googlebookos-fastboot-plan.sh" --replace-fedora "$case_dir/geometry.json" "$case_dir/plan"
        cmp "$work/replacement/android-info.txt" "$case_dir/plan/android-info.txt"
    else
        [[ $status == 1 && ! -s $case_dir/geometry.json ]]
    fi
}
jq '. + {unlocked:"yes","current-slot":"b","partition-size:userdata":"0x00000073D7700000"}' \
    "$work/replacement-vars.json" > "$work/measurement-vars.json"
measure_case success < "$work/measurement-vars.json"
measure_case refused < <(jq 'del(."partition-size:metadata")' "$work/measurement-vars.json")
measure_case refused < <(jq '."partition-size:metadata"="0x1000001"' "$work/measurement-vars.json")
measure_case refused < <(jq '."unlocked"="no"' "$work/measurement-vars.json")
measure_case refused < <(jq '."snapshot-update-status"="merging"' "$work/measurement-vars.json")
printf 'GooglebookOS physical plan accepted by fastboot for both mock slots. Capacity and snapshot refusals precede writes.\n'

#!/usr/bin/env bash
# Exercise stock fastboot update over loopback with non-bootable test images.
set -Eeuo pipefail
export LC_ALL=C
client=${FASTBOOT:-fastboot}
metadata=
super_bytes=4294967296
minimum_super=' 0x100000000'
vendor_boot=false
both_slots=false
if [[ ${1:-} == --vendor-boot ]]; then vendor_boot=true; shift; fi
if [[ ${1:-} == --both-slots ]]; then both_slots=true; shift; fi
[[ $vendor_boot == false || $both_slots == false ]]
(( $# <= 1 ))
if (( $# )); then
    [[ $# == 1 && -f $1 && $(stat -c %s "$1") -le 69632 ]]
    metadata=$(realpath "$1")
    super_bytes=$(lpdump --json "$metadata" | jq -er '.block_devices[0].size|tonumber')
    [[ $super_bytes == 4294967296 || $super_bytes == 6710886400 ]]
    if [[ $super_bytes == 6710886400 ]]; then minimum_super=' 0x190000000'; fi
fi
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
server=''
cleanup() {
    local status=$?
    if [[ -n $server ]]; then kill "$server" 2>/dev/null || :; wait "$server" 2>/dev/null || :; fi
    if ((status != 0)); then
        for log in "$work/"*/*.log; do [[ ! -f $log ]] || tail -n 20 -- "$log" >&2; done
    fi
    find "$work" -depth -delete
}
trap cleanup EXIT
mkdir "$work/images"
(
    cd "$work/images"
    cp "$repo/configs/images/rawhide-fastboot/"{android-info,fastboot-info}.txt .
    if [[ $both_slots == true ]]; then
        cp "$repo/configs/images/rawhide-fastboot/fastboot-info-both-slots.txt.in" fastboot-info.txt
        truncate -s 4096 boot-a.img boot-b.img
        printf 'slot-a' | dd of=boot-a.img conv=notrunc status=none
        printf 'slot-b' | dd of=boot-b.img conv=notrunc status=none
    fi
    truncate -s 4096 boot.img dtbo.img rescue-boot.img
    printf 'Auxiliary RPM fixture\n' > uke-verified-rescue.rpm
    if [[ $vendor_boot == true ]]; then
        truncate -s 4096 vendor_boot.img
        sed -i '/^flash dtbo/i flash vendor_boot vendor_boot.img' fastboot-info.txt
        cat >> android-info.txt <<'RULES'
require has-slot:vendor_boot=yes
require partition-size:vendor_boot_a=0x6000000|0x06000000|0x0000000006000000
require partition-size:vendor_boot_b=0x6000000|0x06000000|0x0000000006000000
RULES
    fi
    # Two valid Android sparse chunks with a 4096-byte block size. The FILL
    # chunk carries one nonzero block, then DONT_CARE covers the rest.
    sparse_fixture() {
        printf '\x3a\xff\x26\xed\x01\x00\x00\x00\x1c\x00\x0c\x00\x00\x10\x00\x00'
        printf '%b' "$1"
        printf '\x02\x00\x00\x00\x00\x00\x00\x00'
        printf '\xc2\xca\x00\x00\x01\x00\x00\x00\x10\x00\x00\x00\x78\x56\x34\x12'
        printf '\xc3\xca\x00\x00%b\x0c\x00\x00\x00' "$2"
    }
    if [[ $super_bytes == 6710886400 ]]; then
        sparse_fixture '\x00\x00\x19\x00' '\xff\xff\x18\x00' > super.img
    else
        sparse_fixture '\x00\x00\x10\x00' '\xff\xff\x0f\x00' > super.img
    fi
    sparse_fixture '\x00\x00\x20\x00' '\xff\xff\x1f\x00' > userdata.img
    sparse_fixture '\x00\x00\x02\x00' '\xff\xff\x01\x00' > linux_boot.img
    cp linux_boot.img esp.img
    truncate -s 4096 shared-boot.img shared-vbmeta.img shared-vbmeta_system.img
    printf '{}\n' > shared-android-cohort.json
    if [[ -n $metadata ]]; then cp "$metadata" super_empty.img; fi
    zip -q "$work/fedora-fixture.zip" ./*
)
if [[ $vendor_boot == false ]]; then
    # shellcheck disable=SC1091
    source "$repo/src/image/fastboot-singleboot-layout.sh"
    profile_dir=$repo/configs/images/rawhide-fastboot
    fastboot_verify_plan "$work/fedora-fixture.zip" "$profile_dir" "$both_slots"
    opposite=true
    if [[ $both_slots == true ]]; then opposite=false; fi
    if fastboot_verify_plan "$work/fedora-fixture.zip" "$profile_dir" "$opposite" >/dev/null 2>&1; then
        echo 'Fastboot slot scope mismatch accepted' >&2
        exit 1
    fi
fi
jq -n '{
    product:"uke", "is-userspace":"no", "current-slot":"a", "slot-count":"2",
    "snapshot-update-status":"none", unlocked:"yes", "version-bootloader":"fixture", "version-baseband":"fixture",
    serialno:"FIXTURE", "max-download-size":"0x00100000",
    "has-slot:vendor_boot":"yes", "partition-size:vendor_boot_a":"0x06000000", "partition-size:vendor_boot_b":"0x06000000",
    "has-slot:boot":"yes", "has-slot:dtbo":"yes", "has-slot:super":"no", "has-slot:userdata":"no",
    "partition-size:boot_a":" 0x06000000", "partition-size:boot_b":" 0x06000000",
    "partition-size:dtbo_a":" 0x01800000", "partition-size:dtbo_b":" 0x01800000",
    "partition-size:super":" 0x00000002A0000000", "partition-size:userdata":" 0x00000073D7700000"
}' > "$work/vars.json"

run_case() {
    local name=$1 slot=$2 condition=$3 port status=0
    local case_dir=$work/$name dtbo
    local -a options=() boot_targets=()
    mkdir "$case_dir"
    cat > "$case_dir/vars.json"
    dtbo=dtbo_$slot
    if [[ $(jq -er '."has-slot:dtbo"' "$case_dir/vars.json") == no ]]; then dtbo=dtbo; fi
    if [[ ${4:-} == explicit ]]; then options=("--slot=$slot"); fi
    if [[ $vendor_boot == true ]]; then boot_targets+=("vendor_boot_$slot"); fi
    if [[ $both_slots == true ]]; then
        boot_targets+=(dtbo_a dtbo_b boot_a boot_b)
        options+=(--skip-reboot)
        mkdir "$case_dir/captured"
    else
        boot_targets+=("$dtbo" "boot_$slot")
    fi
    printf '%s\n' super userdata "${boot_targets[@]}" | jq -Rn '[inputs]' > "$case_dir/allowed.json"
    : > "$case_dir/commands.txt"
    for _ in {1..10}; do
        port=$((30000 + RANDOM % 20000))
        socat -T8 "TCP4-LISTEN:$port,bind=127.0.0.1,nodelay" \
            "EXEC:bash $repo/tests/fastboot-tcp-peer.sh $case_dir" > "$case_dir/server.log" 2>&1 &
        server=$!
        sleep 0.1
        if kill -0 "$server" 2>/dev/null; then break; fi
        wait "$server" || :
        server=''
    done
    [[ -n $server ]]
    timeout --kill-after=2s 20s "$client" -s "tcp:127.0.0.1:$port" "${options[@]}" update "$work/fedora-fixture.zip" > "$case_dir/client.log" 2>&1 || status=$?
    kill "$server" 2>/dev/null || :
    wait "$server" 2>/dev/null || :
    server=''
    case $condition in
        accept)
            [[ $status == 0 ]]
            if [[ $both_slots == true ]]; then
                cmp "$work/images/boot-a.img" "$case_dir/captured/boot_a-000005.img"
                cmp "$work/images/boot-b.img" "$case_dir/captured/boot_b-000006.img"
            fi
            {
                printf 'super %s\nuserdata 8589934592\n' "$super_bytes"
                printf '%s 4096\n' "${boot_targets[@]}"
            } | cmp - "$case_dir/accepted.txt"
            grep -Ev '^(getvar:|download:)' "$case_dir/commands.txt" > "$case_dir/mutations.txt"
            {
                printf 'set_active:%s\nflash:super\nflash:userdata\n' "$slot"
                printf 'flash:%s\n' "${boot_targets[@]}"
                if [[ $both_slots == false ]]; then printf 'reboot\n'; fi
            } | cmp - "$case_dir/mutations.txt"
            if [[ -n $metadata ]]; then
                grep -Fq 'extracting super_empty.img' "$case_dir/client.log"
                if grep -Fq "archive does not contain 'super_empty.img'" "$case_dir/client.log"; then return 1; fi
            fi;;
        reject)
            [[ $status != 0 && $status != 124 && $status != 137 ]]
            grep -Fq 'requirements not met' "$case_dir/client.log"
            if grep -Ev '^getvar:' "$case_dir/commands.txt"; then return 1; fi;;
        undersized)
            [[ $status != 0 && $status != 124 && $status != 137 ]]
            [[ $(cat "$case_dir/too-large.txt") == super && ! -e $case_dir/accepted.txt ]]
            if grep -Eq '^flash:(userdata|boot|dtbo)|^reboot$' "$case_dir/commands.txt"; then return 1; fi;;
    esac
}
run_case poco-512 a accept < <(jq '."partition-size:userdata"=" 0x73D7700000"' "$work/vars.json")
run_case explicit-slot-a a accept explicit < <(jq '."current-slot"="b"' "$work/vars.json")
run_case explicit-slot-b b accept explicit < <(cat "$work/vars.json")
run_case pad-256 b accept < <(jq '."current-slot"="b" |
    ."partition-size:userdata"=" 0x37D7700000"' "$work/vars.json")
run_case pad-128 b accept < <(jq '."current-slot"="b" |
    ."partition-size:userdata"=" 0x1A767FB000"' "$work/vars.json")
# Pad 7 128 GB reported userdata size, with a simulated minimum-size super.
run_case pad-128-minimum b accept < <(jq --arg bytes "$minimum_super" '."current-slot"="b" | ."partition-size:super"=$bytes |
    ."partition-size:userdata"=" 0x1A767FB000"' "$work/vars.json")
# The observed bootloader on slot B reports DTBO through its unqualified alias.
run_case slot-b-dtbo-alias b accept < <(jq '."current-slot"="b" | ."has-slot:dtbo"="no" |
    ."partition-size:dtbo"=."partition-size:dtbo_b"' "$work/vars.json")
run_case foreign a reject < <(jq '.product="foreign"' "$work/vars.json")
run_case fastbootd a reject < <(jq '."is-userspace"="yes"' "$work/vars.json")
run_case snapshot a reject < <(jq '."snapshot-update-status"="merging"' "$work/vars.json")
run_case single-slot a reject < <(jq '."slot-count"="1"' "$work/vars.json")
run_case locked a reject < <(jq '.unlocked="no"' "$work/vars.json")
# The direct interface cannot reject a changed GPT when all other getvars
# match. The guided installers still compare the numeric stock capacities.
run_case modified-gpt a accept < <(jq '."partition-size:userdata"=" 0x6000000000"' "$work/vars.json")
run_case too-small a undersized < <(jq '."partition-size:super"=" 0x20000000"' "$work/vars.json")
if [[ $vendor_boot == true ]]; then
    run_case vendor-boot-missing b reject < <(jq '."has-slot:vendor_boot"="no"' "$work/vars.json")
    run_case vendor-boot-too-small b reject < <(jq '."partition-size:vendor_boot_b"="0x05000000"' "$work/vars.json")
fi
printf 'Fastboot update passed active-slot, explicit slot A and B, 128/256/512 GB geometry, and refusal fixtures.\n'

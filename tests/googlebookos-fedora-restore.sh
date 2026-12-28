#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source "$root/src/device/googlebookos-fastboot-partitions.sh"
source "$root/src/image/fastboot-singleboot-layout.sh"
restore=$root/src/image/package-googlebookos-fedora-restore.sh
verify=$root/src/image/verify-googlebookos-fedora-restore.sh
work=$(mktemp -d)
server=
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n $server ]]; then kill "$server" 2>/dev/null || :; wait "$server" 2>/dev/null || :; fi
    if ((status)) && [[ -f $work/client.log ]]; then tail -20 "$work/client.log" >&2; fi
    find "$work" -depth -delete
    exit "$status"
}
trap cleanup EXIT
mkdir -- "$work/raw" "$work/readback"
destinations=("${googlebookos_boot_destinations[@]}" "${googlebookos_data_destinations[@]}")
printf '%s\n' "${destinations[@]}" | tee "$work/destinations.txt" | jq -R . | jq -s . > "$work/allowed.json"

for partition in "${destinations[@]}"; do
    printf 'distinct offline bytes for %s\n' "$partition" > "$work/raw/$partition.raw"
    truncate -s 4096 "$work/raw/$partition.raw"
done
super=4294967296
layout=$(fastboot_super_layout "$super")
read -r usable rescue swap < <(jq -r '[.usable_payload_bytes,.partitions[1].bytes,.partitions[0].bytes]|@tsv' <<< "$layout")
lpmake --device-size "$super" --super-name super --alignment 1048576 --metadata-size 65536 --metadata-slots 3 \
    --group "uke_linux:$usable" --partition "system_b:none:$rescue:uke_linux" --partition "system_a:none:$swap:uke_linux" \
    --force-full-image --sparse --output "$work/super.sparse"
simg2img "$work/super.sparse" "$work/raw/super.raw"
# Force real Fastboot resparse traffic inside a logical partition while
# keeping the other extents sparse and the liblp geometry unchanged.
dd if=/dev/urandom of="$work/raw/super.raw" bs=1048576 seek=4 count=2 conv=notrunc status=none
truncate -s 1048576 "$work/fedora.raw"
mke2fs -q -F -b 4096 -t ext4 -O '^has_journal' "$work/fedora.raw"
printf 'Fedora user file\n' > "$work/sample"
cat > "$work/debugfs.commands" <<EOF
write $work/sample /sample
set_inode_field /sample uid 1000
ea_set /sample user.restore-check present
EOF
debugfs -w -f "$work/debugfs.commands" "$work/fedora.raw"
e2image -ra "$work/fedora.raw" "$work/raw/userdata.raw"
truncate -s 2097152 "$work/raw/userdata.raw"
jq -n --slurpfile names "$work/allowed.json" --argjson super "$super" '
    {schema_version:1,source:"bootloader-fastboot",product:"uke",current_slot:"a",
     partitions:([$names[0][]|{(.):4096}]|add|.super=$super|.userdata=2097152)}' > "$work/geometry.json"

cp -- "$work/raw/vbmeta_b.raw" "$work/save.raw"
truncate -s 2048 "$work/raw/vbmeta_b.raw"
if bash "$restore" "$work/geometry.json" "$work/raw" "$work/short.zip"; then exit 1; fi
[[ ! -e $work/short.zip ]]
mv -- "$work/save.raw" "$work/raw/vbmeta_b.raw"
cp -- "$work/raw/userdata.raw" "$work/save.raw"
debugfs -w -R 'feature needs_recovery' "$work/raw/userdata.raw"
if bash "$restore" "$work/geometry.json" "$work/raw" "$work/dirty.zip"; then exit 1; fi
[[ ! -e $work/dirty.zip ]]
mv -- "$work/save.raw" "$work/raw/userdata.raw"

bash "$restore" "$work/geometry.json" "$work/raw" "$work/restore.zip"
archive_digest() { sha256sum -- "$1" | cut -d ' ' -f1; }
digest=$(archive_digest "$work/restore.zip")
jq '.current_slot="b"' "$work/geometry.json" > "$work/current-geometry.json"
bash "$verify" "$work/restore.zip" "$digest" "$work/current-geometry.json" | grep -F 'Restore slot a.'
jq '.partitions.init_boot_b=8192' "$work/current-geometry.json" > "$work/wrong-geometry.json"
if bash "$verify" "$work/restore.zip" "$digest" "$work/wrong-geometry.json"; then exit 1; fi
if bash "$verify" "$work/restore.zip" "$(printf '%064d' 0)" "$work/current-geometry.json"; then exit 1; fi
mkdir "$work/changed"
cp --reflink=auto "$work/restore.zip" "$work/changed.zip"
printf 'version 1\nerase userdata\n' > "$work/changed/fastboot-info.txt"
zip -dq "$work/changed.zip" fastboot-info.txt
(cd "$work/changed"; zip -q -0 "$work/changed.zip" fastboot-info.txt)
if bash "$verify" "$work/changed.zip" "$(archive_digest "$work/changed.zip")" "$work/current-geometry.json"; then exit 1; fi
cp --reflink=auto "$work/restore.zip" "$work/changed.zip"
cp "$work/raw/boot_b.raw" "$work/changed/boot_b.img"
printf Z | dd of="$work/changed/boot_b.img" bs=1 seek=7 conv=notrunc status=none
zip -dq "$work/changed.zip" boot_b.img
(cd "$work/changed"; zip -q -0 "$work/changed.zip" boot_b.img)
if bash "$verify" "$work/changed.zip" "$(archive_digest "$work/changed.zip")" "$work/current-geometry.json"; then exit 1; fi
unzip -q "$work/restore.zip" -d "$work/readback"
(cd -- "$work/readback"; sha256sum --check --strict SHA256SUMS)
sed -n 's/^flash //p' "$work/readback/fastboot-info.txt" | awk '$2!=$1".img"{exit 1}{print $1}' |
    cmp - "$work/destinations.txt"
jq -e --slurpfile expected "$work/allowed.json" '.restore_slot=="a" and .ordered_flash_destinations==$expected[0]' \
    "$work/readback/restore-plan.json" >/dev/null
for partition in "${destinations[@]}"; do
    case $partition in
        super|userdata) ;;
        *) cmp "$work/raw/$partition.raw" "$work/readback/$partition.img" ;;
    esac
done
simg2img "$work/readback/userdata.img" "$work/userdata.roundtrip"
e2fsck -fn "$work/userdata.roundtrip"
debugfs -R 'cat /sample' "$work/userdata.roundtrip" | cmp - "$work/sample"
debugfs -R 'stat /sample' "$work/userdata.roundtrip" > "$work/sample.stat"
grep -Eq 'User:[[:space:]]+1000([[:space:]]|$)' "$work/sample.stat"
grep -F 'user.restore-check (7) = "present"' "$work/sample.stat"

jq -n '{product:"uke","is-userspace":"no",unlocked:"yes","slot-count":"2","current-slot":"b",
    "version-bootloader":"synthetic","version-baseband":"synthetic",serialno:"SYNTHETIC",
    "snapshot-update-status":"none","max-download-size":"0x00100000"}' > "$work/vars.json"
while IFS=$'\t' read -r partition bytes; do
    printf -v size '0x%x' "$bytes"
    jq --arg part "$partition" --arg size "$size" '. + {("partition-size:"+$part):$size,
        ("has-slot:"+$part):"no",("is-logical:"+$part):"no"}' "$work/vars.json" > "$work/next.json"
    mv -- "$work/next.json" "$work/vars.json"
done < <(jq -r '.partitions | to_entries[] | [.key,.value] | @tsv' "$work/geometry.json")
: > "$work/commands.txt"
mkdir "$work/captured"
for _ in {1..10}; do
    port=$((30000 + RANDOM % 20000))
    socat -T8 "TCP4-LISTEN:$port,bind=127.0.0.1,nodelay,reuseaddr,fork" \
        "EXEC:bash $root/tests/fastboot-tcp-peer.sh $work" > "$work/server.log" 2>&1 &
    server=$!
    sleep 0.1
    if kill -0 "$server" 2>/dev/null; then break; fi
    wait "$server" || :
    server=
done
[[ -n $server ]]
device=tcp:127.0.0.1:$port
timeout --kill-after=2s 20s fastboot -s "$device" --skip-reboot update "$work/restore.zip" > "$work/client.log" 2>&1
sed -n 's/^flash://p' "$work/commands.txt" | uniq | cmp - "$work/destinations.txt"
super_chunks=("$work/captured/"super-*.img)
(( ${#super_chunks[@]} > 1 ))
simg2img "${super_chunks[@]}" "$work/wire-super.raw"
cmp "$work/raw/super.raw" "$work/wire-super.raw"
simg2img "$work/captured/"userdata-*.img "$work/wire-userdata.raw"
cmp "$work/userdata.roundtrip" "$work/wire-userdata.raw"
for partition in "${destinations[@]}"; do
    case $partition in
        super|userdata) ;;
        *) cmp "$work/raw/$partition.raw" "$work/captured/$partition-"*.img ;;
    esac
done
awk '/^reboot$|^set_active:a$/ {exit 1} END {if (!NR) exit 1}' "$work/commands.txt"
timeout 5s fastboot -s "$device" set_active a >> "$work/client.log" 2>&1
[[ $(tail -n1 "$work/commands.txt") == set_active:a ]]
jq '."partition-size:init_boot_b"="0x2000"' "$work/vars.json" > "$work/next.json"
mv -- "$work/next.json" "$work/vars.json"
: > "$work/commands.txt"
if timeout --kill-after=2s 20s fastboot -s "$device" --skip-reboot update "$work/restore.zip" > "$work/client.log" 2>&1; then exit 1; fi
grep -q 'requirements not met' "$work/client.log"
awk '!/^getvar:/ {exit 1} END {if (!NR) exit 1}' "$work/commands.txt"
printf 'Fedora restore bytes, ext4 data and all 13 Fastboot wire destinations passed.\n'

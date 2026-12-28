#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke Fedora restoration: %s\n' "$*" >&2; exit 1; }

[[ $# == 3 && -f $1 && ! -L $1 && -d $2 && ! -L $2 && $3 == *.zip && ! -e $3 && ! -L $3 ]] ||
    fail "usage: ${0##*/} MEASURED_GEOMETRY OFFLINE_RAW_PARTITIONS NEW_ZIP"
geometry=$(realpath -e -- "$1")
snapshot=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
parent=${output%/*}
[[ -d $parent ]] || fail 'output parent is missing'
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=src/image/fastboot-requirements.sh
source "$root/fastboot-requirements.sh"
# shellcheck source=src/device/googlebookos-fastboot-partitions.sh
source "$root/../device/googlebookos-fastboot-partitions.sh"
destinations=("${googlebookos_boot_destinations[@]}" "${googlebookos_data_destinations[@]}")
partition_names=$(printf '%s\n' "${destinations[@]}" | jq -R . | jq -s .)
slot=$(jq -er 'select(.schema_version == 1 and .source == "bootloader-fastboot") |
    .current_slot | select(. == "a" or . == "b")' "$geometry") || fail 'bootloader geometry with a captured slot is required'
requirements=$(fastboot_partition_requirements "$partition_names" "$geometry") || fail 'geometry does not cover every restore destination'

declare -A capacities=()
raw_bundle_bytes=0
for partition in "${destinations[@]}"; do
    source_file=$snapshot/$partition.raw
    capacity=$(jq -er --arg name "$partition" '.partitions[$name] | select(. % 4096 == 0)' "$geometry") ||
        fail "unsupported capacity for $partition"
    [[ -f $source_file && ! -L $source_file && $(stat -c %s -- "$source_file") == "$capacity" ]] ||
        fail "expected the full offline raw snapshot of $partition"
    capacities[$partition]=$capacity
    if [[ $partition != userdata ]]; then
        raw_bundle_bytes=$((raw_bundle_bytes + capacity))
    fi
done

[[ $(blkid -p -s TYPE -o value "$snapshot/userdata.raw") == ext4 ]] || fail 'expected offline ext4 Fedora userdata'
ext4_header=$(dumpe2fs -h "$snapshot/userdata.raw" 2>/dev/null) || fail 'cannot read the ext4 superblock'
grep -Eq '^Filesystem state:[[:space:]]+clean$' <<< "$ext4_header" || fail 'userdata is not clean'
if grep -Eq '^Filesystem features:.*[[:space:]]needs_recovery([[:space:]]|$)' <<< "$ext4_header"; then
    fail 'userdata still requires journal replay'
fi
read -r blocks free blocksize < <(awk '
    /^Block count:/ {count = $3} /^Free blocks:/ {free = $3} /^Block size:/ {size = $3}
    END {print count, free, size}' <<< "$ext4_header")
[[ $blocks =~ ^[1-9][0-9]{0,9}$ && $free =~ ^[0-9]{1,10}$ && $blocksize == 4096 ]] ||
    fail 'invalid ext4 block geometry'
(( blocks * blocksize <= capacities[userdata] && free < blocks )) || fail 'ext4 extent exceeds userdata'

# Charge both staging and the ZIP at full super/boot size. Charge only used
# ext4 blocks and the maximum sparse header overhead for the data image.
staged_upper=$((raw_bundle_bytes + (blocks - free) * blocksize + (blocks + capacities[super] / 4096) * 12 + 65536))
available=$(df -B1 --output=avail -- "$parent" | tail -n1)
read -r total_inodes free_inodes < <(df --output=itotal,iavail -- "$parent" | tail -n1)
[[ $total_inodes == 0 || $free_inodes == - || $free_inodes =~ ^[0-9]+$ && $free_inodes -ge 64 ]] ||
    fail 'insufficient output inodes'
(( available >= 2 * staged_upper + 1073741824 )) || fail 'insufficient space for staging, the archive and a 1 GiB reserve'

work=$(mktemp -d -- "$parent/.fedora-restore.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -- "$work/payload"
payload=$work/payload
e2fsck -fn "$snapshot/userdata.raw" || fail 'offline userdata must pass the read-only ext4 check'
TMPDIR=$work bash "$root/inspect-fastboot-super.sh" --image "${capacities[super]}" "$snapshot/super.raw" \
    > "$payload/super-layout.json" || fail 'expected the installed Fedora rescue and swap layout'

img2simg "$snapshot/super.raw" "$payload/super.img" 4096
ext2simg -c "$snapshot/userdata.raw" "$payload/userdata.img"
for partition in super userdata; do
    read -r magic version sizes size total < <(od -An -v --endian=little -N20 -tu4 "$payload/$partition.img" | xargs)
    expected_blocks=$((capacities[$partition] / 4096))
    [[ $partition != userdata ]] || expected_blocks=$blocks
    [[ $magic == 3978755898 && $version == 1 && $sizes == 786460 && $size == 4096 && $total == "$expected_blocks" ]] ||
        fail "bad sparse extent for $partition"
done

printf '%s\nrequire unlocked=yes\nrequire snapshot-update-status=none\nrequire current-slot=a|b\n' "$requirements" \
    > "$payload/android-info.txt"
printf 'version 1\n' > "$payload/fastboot-info.txt"
images=()
for partition in "${destinations[@]}"; do
    case $partition in
        super|userdata) ;;
        *) cp --reflink=auto -- "$snapshot/$partition.raw" "$payload/$partition.img" ;;
    esac
    printf 'flash %s %s.img\n' "$partition" "$partition" >> "$payload/fastboot-info.txt"
    images+=("$partition.img")
done
jq -n --arg slot "$slot" --argjson destinations "$partition_names" --slurpfile geometry "$geometry" '
    {schema_version:1,product:"uke",source:"offline-fedora-ext4-snapshot",restore_slot:$slot,
     ordered_flash_destinations:$destinations,partition_bytes:$geometry[0].partitions,
     userdata_policy:"preserve_ext4_allocated_blocks"}' > "$payload/restore-plan.json"
cat > "$payload/README.txt" <<EOF
Uke Fedora restoration from one offline partition capture

Keep this archive private. It contains the captured Fedora files and accounts.
Use it only on the same unlocked Uke, after matching the archive checksum and
the captured device and checking the bootloader partition sizes.

Run fastboot --skip-reboot update with this ZIP. Wait for the entire update
to succeed before running fastboot set_active $slot and fastboot reboot.
Use the same explicitly selected device for every command. Use the plain update
command so Fastboot keeps the restored userdata filesystem.
EOF
(
    cd -- "$payload"
    files=(README.txt android-info.txt fastboot-info.txt restore-plan.json super-layout.json "${images[@]}")
    sha256sum -- "${files[@]}" > SHA256SUMS
    zip -q -0 "$work/restore.zip" "${files[@]}" SHA256SUMS
    unzip -tq "$work/restore.zip"
)
mv -nT -- "$work/restore.zip" "$output"
[[ ! -e $work/restore.zip ]] || fail 'output archive appeared during the build'
sha256sum -- "$output"

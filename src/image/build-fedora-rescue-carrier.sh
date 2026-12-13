#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Assemble a fresh standalone Fedora Super carrier from pinned regular files.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC
umask 077
fail() { printf 'UKE_FEDORA_CARRIER_REJECTED: %s\n' "$*" >&2; exit 1; }
trap 'fail "assembly failed at line $LINENO"' ERR

[[ $# == 10 ]] ||
    fail "usage: ${0##*/} SUPER_BYTES ESP ESP_SHA256 BOOT BOOT_SHA256 VERITY VERITY_REPORT REPORT_SHA256 FRESH_SWAP_UUID NEW_OUTPUT"
super=$1
swap_uuid=$9
[[ $swap_uuid =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ &&
    $swap_uuid =~ [1-9a-f] ]] || fail 'a nonzero lowercase UUID is required for the fresh swap'
for tool in lpmake lpdump simg2img fsck.fat blkid mkswap e2fsck resize2fs dumpe2fs debugfs veritysetup jq; do
    command -v "$tool" >/dev/null || fail "missing host tool $tool"
done
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=packaging/rpm/protected-cohort-source-check/src/image/rescue-verity-layout.sh
source "$here/../../packaging/rpm/protected-cohort-source-check/src/image/rescue-verity-layout.sh"

regular_input() {
    [[ -f $1 && ! -L $1 ]] && realpath -e -- "$1"
}
esp=$(regular_input "$2") || fail 'ESP must be a regular file'
boot=$(regular_input "$4") || fail 'Fedora boot must be a regular file'
verity=$(regular_input "$6") || fail 'verity container must be a regular file'
report=$(regular_input "$7") || fail 'verity report must be a regular file'
parent=$(realpath -e -- "$(dirname -- "${10}")") || fail 'output parent is unavailable'
name=$(basename -- "${10}")
output=$parent/$name
[[ $name != . && $name != .. && -d $parent && -O $parent && -w $parent && ! -e $output && ! -L $output ]] ||
    fail 'output must be new and its parent must be owned by the caller'

sha() {
    local digest
    digest=$(sha256sum < "$1") || return
    printf '%s\n' "${digest%% *}"
}
pin() {
    [[ $2 =~ ^[0-9a-f]{64}$ && $(sha "$1") == "$2" ]]
}
range_sha() {
    dd if="$1" bs=1M iflag=skip_bytes,count_bytes,fullblock skip="$2" count="$3" status=none |
        sha256sum | cut -d ' ' -f 1
}
state() {
    [[ -f $1 && ! -L $1 ]] && stat -c '%d %i %s %y %z' -- "$1"
}
esp_state=$(state "$esp")
boot_state=$(state "$boot")
verity_state=$(state "$verity")
report_state=$(state "$report")
rescue_bytes=$(stat -c %s -- "$verity")
extent=$(standalone_rescue_extent "$super" "$rescue_bytes") || fail 'invalid standalone Fedora extent'
geometry=$(rescue_verity_layout "$rescue_bytes")
maximum=$(jq -er '.maximum_image_mib * 1048576' "$here/../../configs/images/rescue-rawhide.json")
((rescue_bytes <= maximum)) || fail 'verity container exceeds the standalone Fedora profile limit'
prefix=1048576
swap_bytes=8589934592
esp_bytes=536870912
esp_start=$((prefix + swap_bytes))
boot_start=$((esp_start + esp_bytes))
rescue_start=$((super - rescue_bytes))
boot_bytes=$((rescue_start - boot_start))
boot_input_bytes=$(stat -c %s -- "$boot")
[[ $(stat -c %s -- "$esp") == "$esp_bytes" &&
    ( $boot_input_bytes == "$boot_bytes" || $boot_input_bytes == "$((super - boot_start))" ) ]] ||
    fail 'ESP or boot input length differs from the Fedora allocation'
(( $(stat -c %s -- "$report") <= 65536 )) || fail 'verity report exceeds size limit'

# Budget a full copy of old boot, every populated output extent, metadata
# and working space, plus a 2 GiB reserve. Fresh swap contains only one page.
available=$(df -Pk -- "$parent" | awk 'NR == 2 {print $4}')
read -r inode_total inode_free < <(df --output=itotal,iavail -- "$parent" | awk 'NR == 2')
required_kib=$(((boot_input_bytes + boot_bytes + esp_bytes + rescue_bytes + 134217728 + 2147483648 + 1023) / 1024))
[[ $available =~ ^[0-9]+$ && $inode_total =~ ^[0-9]+$ && $inode_free =~ ^[0-9]+$ ]] ||
    fail 'cannot determine available output space or inodes'
((available >= required_kib && (inode_total == 0 || inode_free >= 64))) ||
    fail "carrier assembly needs $required_kib KiB free including the reserve and 64 available inodes on fixed-inode filesystems"

work=$(mktemp -d -- "$parent/.uke-fedora-carrier.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
result=$work/result
mkdir -- "$result"
cp -- "$report" "$result/rescue-verity.json"
pin "$result/rescue-verity.json" "$8" || fail 'verity report digest differs from its pin'
verity_args=$(jq -ers --argjson layout "$geometry" '
    select(length == 1) | .[0] |
    select(.schema_version == 1 and .artifact_kind == "unqualified-verity-rescue-container" and
        .layout == $layout and .original_tool_userspace_verification_passed == true and
        ([.container_sha256, .root_hash, .salt] | all(.[]; test("^[0-9a-f]{64}$")))) |
    [.container_sha256, .root_hash, .salt, .layout.data_blocks, .layout.hash_offset_bytes] | @tsv
' "$result/rescue-verity.json") || fail 'verity report differs from the standalone geometry'
read -r verity_sha root_hash salt data_blocks hash_offset <<< "$verity_args"
pin "$esp" "$3" || fail 'ESP digest differs from its pin'
pin "$verity" "$verity_sha" || fail 'verity container digest differs from the pinned report'
timeout --kill-after=2s 120s veritysetup --no-superblock --format=1 --hash=sha256 \
    --data-block-size=4096 --hash-block-size=4096 --data-blocks="$data_blocks" \
    --hash-offset="$hash_offset" --salt="$salt" verify "$verity" "$verity" "$root_hash" ||
    fail 'dm-verity verification failed'

[[ $(blkid -p -s TYPE -o value -- "$esp") == vfat ]] || fail 'ESP is not FAT'
esp_uuid=$(blkid -p -s UUID -o value -- "$esp")
fsck.fat -n "$esp" >/dev/null || fail 'ESP filesystem is not clean'
boot_copy=$work/boot.raw
cp --reflink=auto --sparse=always -- "$boot" "$boot_copy"
chmod 0600 -- "$boot_copy"
pin "$boot_copy" "$5" || fail 'Fedora boot digest differs from its pin'

boot_identity() {
    local identity
    identity=$(dumpe2fs -h "$1" 2>/dev/null) || return
    awk '
        /^Filesystem (volume name|UUID|features):/ { print }
    ' <<< "$identity"
}
ext4_bytes() {
    local fields
    fields=$(dumpe2fs -h "$1" 2>/dev/null) || return
    awk '/^Block count:/ {n=$3} /^Block size:/ {b=$3}
         END {if (b != 4096 || n < 1) exit 1; printf "%.0f\n", n*b}' <<< "$fields"
}
[[ $(blkid -p -s TYPE -o value -- "$verity") == ext4 &&
   $(blkid -p -s LABEL -o value -- "$verity") == FEDORA_RESCUE &&
   $(ext4_bytes "$verity") == "$hash_offset" ]] || fail 'verity data does not contain the declared Fedora rescue filesystem'
e2fsck -fn "$verity" > "$work/rescue-check.log" 2>&1 || fail 'verity rescue filesystem is not clean'
debug_read() {
    debugfs -R "$2" "$1" 2>"$work/debugfs.err" || return
    ! grep -qv '^debugfs [0-9]' "$work/debugfs.err"
}
debug_text() {
    local output
    output=$(debug_read "$1" "$2" | head -c 1048576) || return
    ((${#output} < 1048576)) || return 1
    printf '%s\n' "$output"
}
# Compare every directory entry and file, including owner/mode, links,
# timestamps and raw extended attribute values. Read by inode so a filename
# can never become a debugfs command or a host output path.
boot_inventory() (
    ulimit -f 32768 || return
    local img=$1 i inode mode uid gid name size entries path info target keys key digest count=0
    local -a dirs=(2) paths=('')
    local -A first=([2]=/)

    for ((i=0; i<${#dirs[@]}; i++)); do
        entries=$(debug_text "$img" "ls -p <${dirs[i]}>") || return
        entries=$(awk -F / '
            !NF || $0 == "/0/000000/0/0//0/" {next}
            NF != 8 || $2 !~ /^[1-9][0-9]*$/ || $3 !~ /^[0-7]{6}$/ ||
                $4 !~ /^[0-9]+$/ || $5 !~ /^[0-9]+$/ || $6 == "" || $6 ~ /[[:cntrl:]]/ {exit 1}
            $6 != ".." {print}
        ' <<< "$entries" | sort -t / -k6,6) || return
        while IFS=/ read -r _ inode mode uid gid name size _; do
            [[ -n $inode ]] || continue
            path=${paths[i]}/$name
            if [[ $name == . ]]; then
                ((i == 0)) || continue
                path=/
            elif [[ $mode == 04* ]]; then
                [[ ! -v first[$inode] ]] || return 1
                dirs+=("$inode")
                paths+=("$path")
            fi
            [[ $mode == 04* || $mode == 10* || $mode == 12* ]] || return 1
            # Bound audit storage even if the input contains excessive small files.
            ((${#path} <= 4096 && ++count <= 8192)) || return 1
            if [[ ! -v first[$inode] ]]; then first[$inode]=$path; fi
            info=$(debug_text "$img" "stat <$inode>") || return
            printf '%s\t%s\t%s\t%s\t%s\n' "$path" "$mode" "$uid" "$gid" "${first[$inode]}"
            awk '
                /^Inode:/ {sub(/^.*Flags:/,"Flags:"); print}
                /^User:/ {sub(/[[:space:]]+Size:.*/,""); print}
                /^Links:/ {sub(/[[:space:]]+Blockcount:.*/,""); print}
                /^[[:space:]]*(ctime|atime|mtime|crtime):/ {print}
            ' <<< "$info"
            if [[ $mode == 12* && $info == *$'\nFast link dest: '* ]]; then
                target=${info#*$'\nFast link dest: '}
                digest=$(printf '%s' "$target" | sha256sum | cut -d ' ' -f 1) || return
                printf 'symlink\t%s\n' "$digest"
            elif [[ $mode != 04* ]]; then
                digest=$(debug_read "$img" "cat <$inode>" | sha256sum | cut -d ' ' -f 1) || return
                printf 'bytes\t%s\t%s\n' "$size" "$digest"
            fi
            keys=$(debug_read "$img" "ea_list <$inode>" | awk '
                /^Extended attributes:$/ || !NF {next}
                $1 !~ /^[a-zA-Z0-9_.-]+$/ || $2 !~ /^\([0-9]+\)$/ {exit 1}
                {print $1}
            ' | sort) || return
            while IFS= read -r key; do
                [[ -n $key ]] || continue
                digest=$(debug_read "$img" "ea_get -f /dev/stdout <$inode> $key" | sha256sum | cut -d ' ' -f 1) || return
                printf 'xattr\t%s\t%s\n' "$key" "$digest"
            done <<< "$keys"
        done <<< "$entries"
    done
)

[[ $(blkid -p -s TYPE -o value -- "$boot_copy") == ext4 ]] || fail 'Fedora boot is not ext4'
e2fsck -fn "$boot_copy" >"$work/boot-before.log" 2>&1 || fail 'original Fedora boot filesystem is not clean'
[[ $(ext4_bytes "$boot_copy") == "$boot_input_bytes" ]] || fail 'Fedora boot superblock differs from its input length'
identity=$(boot_identity "$boot_copy")
boot_inventory "$boot_copy" > "$work/boot-before" || fail 'cannot audit original Fedora boot files'
if ((boot_input_bytes != boot_bytes)); then
    resize2fs "$boot_copy" "$((boot_bytes / 4096))" >"$work/resize.log" 2>&1 ||
        fail 'Fedora boot filesystem cannot shrink to the standalone extent'
fi
[[ $(stat -c %s -- "$boot_copy") == "$boot_bytes" &&
   $(ext4_bytes "$boot_copy") == "$boot_bytes" &&
   $(boot_identity "$boot_copy") == "$identity" ]] || fail 'Fedora boot identity or size changed unexpectedly'
e2fsck -fn "$boot_copy" >"$work/boot-after.log" 2>&1 || fail 'resized Fedora boot filesystem is not clean'
boot_inventory "$boot_copy" > "$work/boot-after" || fail 'cannot audit resized Fedora boot files'
cmp -s -- "$work/boot-before" "$work/boot-after" || fail 'resizing changed Fedora boot files or inode metadata'
boot_uuid=$(blkid -p -s UUID -o value -- "$boot_copy")
boot_sha=$(sha "$boot_copy")

swap=$work/swap.raw
truncate -s "$swap_bytes" -- "$swap"
mkswap --pagesize 4096 --label linux_swap --uuid "$swap_uuid" "$swap" >"$work/mkswap.log" 2>&1 ||
    fail 'cannot initialize the fresh swap header'
[[ $(blkid -p -s TYPE -o value -- "$swap") == swap &&
   $(blkid -p -s LABEL -o value -- "$swap") == linux_swap &&
   $(blkid -p -s UUID -o value -- "$swap") == "$swap_uuid" &&
   $(dd if="$swap" bs=1 skip=4086 count=10 status=none) == SWAPSPACE2 &&
   $(od -An -v -j1024 -N12 -tu1 "$swap" | xargs) == '1 0 0 0 255 255 31 0 0 0 0 0' ]] ||
    fail 'fresh swap header differs from its pinned identity or 8 GiB extent'
swap_sha=$(sha "$swap")

carrier=$result/super.raw
group=fedora_volumes
usable=$((super - prefix))
lpmake --device-size "$super" --super-name super --alignment "$prefix" \
    --metadata-size 65536 --metadata-slots 3 --group "$group:$usable" \
    --partition "system_a:none:$swap_bytes:$group" --partition "fedora_esp:none:$esp_bytes:$group" \
    --partition "fedora_boot:none:$boot_bytes:$group" --partition "fedora_rescue:readonly:$rescue_bytes:$group" \
    --sparse --force-full-image --output "$work/metadata.sparse" >"$work/lpmake.log" 2>&1 ||
    fail 'lpmake could not assemble standalone Fedora metadata'
simg2img "$work/metadata.sparse" "$carrier"
[[ -f $carrier && ! -L $carrier && $(stat -c %s -- "$carrier") == "$super" ]] ||
    fail 'decoded carrier length differs from the requested Super capacity'
metadata_sha=$(range_sha "$carrier" 0 "$prefix")
place() {
    dd if="$1" of="$carrier" bs=1M iflag=count_bytes,fullblock count="$3" \
        oflag=seek_bytes seek="$2" conv=sparse,notrunc status=none
}
place "$swap" "$prefix" "$swap_bytes"
place "$esp" "$esp_start" "$esp_bytes"
place "$boot_copy" "$boot_start" "$boot_bytes"
place "$verity" "$rescue_start" "$rescue_bytes"
[[ $(stat -c %s -- "$carrier") == "$super" && $(range_sha "$carrier" 0 "$prefix") == "$metadata_sha" ]] ||
    fail 'writing logical payloads changed Super metadata or length'
[[ $(range_sha "$carrier" "$prefix" "$swap_bytes") == "$swap_sha" ]] || fail 'swap extent readback differs'
[[ $(range_sha "$carrier" "$esp_start" "$esp_bytes") == "$3" ]] || fail 'ESP extent readback differs'
[[ $(range_sha "$carrier" "$boot_start" "$boot_bytes") == "$boot_sha" ]] || fail 'boot extent readback differs'
[[ $(range_sha "$carrier" "$rescue_start" "$rescue_bytes") == "$verity_sha" ]] || fail 'verity extent readback differs'

# Verify both original geometry blocks and each metadata copy independently.
# Isolated readers run against sparse views with the other copy disabled.
dd if="$carrier" of="$work/prefix.raw" bs=1M count=1 iflag=fullblock status=none
cmp -s -n 4096 -i 4096:8192 -- "$work/prefix.raw" "$work/prefix.raw" ||
    fail 'primary and backup LP geometry differ'
parts=(system_a fedora_esp fedora_boot fedora_rescue)
starts=("$prefix" "$esp_start" "$boot_start" "$rescue_start")
lengths=("$swap_bytes" "$esp_bytes" "$boot_bytes" "$rescue_bytes")
attrs=(none none none readonly)
expected=$work/layout.txt
{
    printf '%s\n' 'Metadata version: 10.0' 'Metadata size: 592 bytes' 'Metadata max size: 65536 bytes' \
        'Metadata slot count: 3' 'Header flags: none' 'Partition table:' '------------------------'
    for i in "${!parts[@]}"; do
        printf '  Name: %s\n  Group: %s\n  Attributes: %s\n  Extents:\n    0 .. %s linear super %s\n------------------------\n' \
            "${parts[i]}" "$group" "${attrs[i]}" "$((lengths[i] / 512 - 1))" "$((starts[i] / 512))"
    done
    printf '%s\n' 'Super partition layout:' '------------------------'
    for i in "${!parts[@]}"; do
        printf 'super: %s .. %s: %s (%s sectors)\n' "$((starts[i] / 512))" \
            "$(((starts[i] + lengths[i]) / 512))" "${parts[i]}" "$((lengths[i] / 512))"
    done
    printf '%s\n' '------------------------' 'Block device table:' '------------------------' \
        '  Partition name: super' '  First sector: 2048' "  Size: $super bytes" '  Flags: none' \
        '------------------------' 'Group table:' '------------------------' '  Name: default' \
        '  Maximum size: 0 bytes' '  Flags: none' '------------------------' "  Name: $group" \
        "  Maximum size: $usable bytes" '  Flags: none' '------------------------'
} > "$expected"
for slot in 0 1 2; do
    primary=$((3 + 16 * slot))
    backup=$((3 + 16 * (3 + slot)))
    cmp -s -n 65536 -i "$((primary * 4096)):$((backup * 4096))" -- "$work/prefix.raw" "$work/prefix.raw" ||
        fail "LP slot $slot metadata copies differ"
    for disabled in 0 "$primary" "$backup"; do
        view=$carrier
        if ((disabled)); then
            view=$work/metadata-view.raw
            cp -- "$work/prefix.raw" "$view"
            truncate -s "$super" -- "$view"
            dd if=/dev/zero of="$view" bs=4096 seek="$disabled" count=1 conv=notrunc status=none
        fi
        timeout --kill-after=2s 10s lpdump --slot="$slot" "$view" 2>"$work/lpdump.err" |
            sed -e '/^Slot [0-2]:$/d' -e 's/[[:blank:]]*$//' > "$work/layout-readback.txt"
        cmp -s -- "$expected" "$work/layout-readback.txt" || fail "LP slot $slot readback differs from standalone Fedora geometry"
    done
    # The last view has its backup disabled. Disable its primary too, and
    # show liblp cannot silently satisfy the slot from unrelated metadata.
    dd if=/dev/zero of="$view" bs=4096 seek="$primary" count=1 conv=notrunc status=none
    missing_status=0
    timeout --kill-after=2s 10s lpdump --slot="$slot" "$view" >"$work/missing.log" 2>&1 || missing_status=$?
    # Fedora lpdump uses EX_NOINPUT when neither copy can be read.
    [[ $missing_status == 66 ]] || fail "LP slot $slot did not reject both missing metadata copies"
    timeout --kill-after=2s 10s lpdump --json --slot="$slot" "$carrier" > "$result/lp-slot-$slot.json"
    jq -e --arg super "$super" '
        .block_devices == [{name:"super", size:$super, block_size:"4096", alignment:"1048576"}]
    ' "$result/lp-slot-$slot.json" >/dev/null || fail "LP slot $slot block size or alignment differs"
done

[[ $(state "$esp") == "$esp_state" && $(state "$boot") == "$boot_state" &&
   $(state "$verity") == "$verity_state" && $(state "$report") == "$report_state" ]] ||
    fail 'a pinned input changed during assembly'
jq -n --argjson extent "$extent" --arg esp "$3" --arg esp_uuid "$esp_uuid" --arg boot "$5" \
    --arg boot_uuid "$boot_uuid" --arg boot_readback "$boot_sha" --arg boot_inventory "$(sha "$work/boot-after")" \
    --arg verity "$verity_sha" --arg swap "$swap_sha" --arg swap_uuid "$swap_uuid" \
    --arg metadata "$metadata_sha" --arg report "$8" --argjson boot_input_bytes "$boot_input_bytes" \
    --argjson boot_bytes "$boot_bytes" '
    {schema_version:1,artifact_kind:"offline-fedora-standalone-rescue-carrier",
     layout:"fedora-standalone-rescue-v1", logical_block_bytes:4096, extent:$extent,
     metadata_sha256:$metadata, verified_metadata_slots:[0,1,2], verified_metadata_copies:6,
     esp:{sha256:$esp,uuid:$esp_uuid}, boot:{input_sha256:$boot,input_bytes:$boot_input_bytes,
      sha256:$boot_readback,bytes:$boot_bytes,uuid:$boot_uuid,inventory_sha256:$boot_inventory},
     verity:{sha256:$verity,report_sha256:$report,original_tool_verified:true},
     swap:{fresh:true,label:"linux_swap",uuid:$swap_uuid,sha256:$swap,activation_verified:false},
     device_write_executed:false, enrollment_verified:false, operating_system_booted:false}
' > "$result/carrier.json"
for tool in lpmake lpdump simg2img; do
    printf '%s  %s\n' "$(sha "$(command -v "$tool")")" "$tool"
done > "$result/android-tool-checksums.txt"
(cd -- "$result"; sha256sum -- super.raw carrier.json rescue-verity.json lp-slot-?.json android-tool-checksums.txt) > "$result/SHA256SUMS"
chmod 0444 -- "$result/"*
sync -- "$result/"*
sync -- "$result"
mv -T --no-copy --no-clobber -- "$result" "$output"
[[ ! -e $result ]] || fail 'output already exists'
sync -- "$parent"
printf 'Constructed and independently read back %s\n' "$output/super.raw"

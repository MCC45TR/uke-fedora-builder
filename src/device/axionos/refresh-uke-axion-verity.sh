# SPDX-License-Identifier: MIT
# Source this on the build host with the pinned veritysetup path in $verity.
refresh_verity() {
    local image=$1 part=$2
    local tree_offset tree_bytes fec_offset fec_bytes salt old_digest vbmeta_offset descriptor_offset
    local auth_bytes partition_bytes salt_bytes digest_bytes digest_offset digest image_bytes number
    image_bytes=$(stat -c %s "$image")
    avbtool info_image --image "$image" > descriptor
    grep -Eq '^Algorithm: +NONE$' descriptor
    grep -Eq "^ +Partition Name: +$part$" descriptor
    grep -Eq '^ +FEC num roots: +2$' descriptor
    grep -Eq '^ +Hash Algorithm: +sha256$' descriptor
    grep -Eq '^ +Data Block Size: +4096 bytes$' descriptor
    grep -Eq '^ +Hash Block Size: +4096 bytes$' descriptor
    tree_offset=$(sed -nE 's/^ +Tree Offset: +([0-9]+)$/\1/p' descriptor)
    tree_bytes=$(sed -nE 's/^ +Tree Size: +([0-9]+) bytes$/\1/p' descriptor)
    fec_offset=$(sed -nE 's/^ +FEC offset: +([0-9]+)$/\1/p' descriptor)
    fec_bytes=$(sed -nE 's/^ +FEC size: +([0-9]+) bytes$/\1/p' descriptor)
    salt=$(sed -nE 's/^ +Salt: +([a-f0-9]{64})$/\1/p' descriptor)
    old_digest=$(sed -nE 's/^ +Root Digest: +([a-f0-9]{64})$/\1/p' descriptor)
    vbmeta_offset=$(sed -nE 's/^VBMeta offset: +([0-9]+)$/\1/p' descriptor)
    for number in "$tree_offset" "$tree_bytes" "$fec_offset" "$fec_bytes" "$vbmeta_offset"; do
        [[ $number =~ ^[0-9]{1,10}$ ]]
    done
    [[ $salt =~ ^[0-9a-f]{64}$ && $old_digest =~ ^[0-9a-f]{64}$ ]]
    ((tree_offset % 4096 == 0 && fec_offset == tree_offset + tree_bytes &&
      fec_offset + fec_bytes <= vbmeta_offset))
    # An unsigned footer embeds the AVB0 header and a leading hashtree descriptor.
    [[ $(dd if="$image" iflag=skip_bytes,count_bytes skip="$vbmeta_offset" count=4 status=none) == AVB0 ]]
    read -r auth_bytes < <(od -An -t u8 -j "$((vbmeta_offset + 12))" -N8 --endian=big "$image")
    read -r descriptor_offset < <(od -An -t u8 -j "$((vbmeta_offset + 96))" -N8 --endian=big "$image")
    [[ $auth_bytes == 0 && $descriptor_offset == 0 ]]
    descriptor_offset=$((vbmeta_offset + 256))
    [[ $(od -An -t u8 -j "$descriptor_offset" -N8 --endian=big "$image" | tr -d ' ') == 1 ]]
    # The variable fields follow the 180-byte AvbHashtreeDescriptor record.
    read -r partition_bytes salt_bytes digest_bytes < <(
        od -An -t u4 -j "$((descriptor_offset + 104))" -N12 --endian=big "$image")
    [[ $partition_bytes == "${#part}" && $salt_bytes == 32 && $digest_bytes == 32 ]]
    digest_offset=$((descriptor_offset + 180 + partition_bytes + salt_bytes))
    [[ $(dd if="$image" iflag=skip_bytes,count_bytes skip="$digest_offset" count=32 status=none |
        xxd -p -c32) == "$old_digest" ]]
    rm -f verity-tree verity-fec
    truncate -s "$tree_bytes" verity-tree
    truncate -s "$fec_bytes" verity-fec
    "$verity" --no-superblock --format=1 --data-blocks="$((tree_offset / 4096))" \
        --data-block-size=4096 --hash-block-size=4096 --hash=sha256 --salt="$salt" \
        --fec-roots=2 --fec-device="$PWD/verity-fec" format "$image" "$PWD/verity-tree" > verity.log
    [[ $(stat -c %s verity-tree) == "$tree_bytes" && $(stat -c %s verity-fec) == "$fec_bytes" ]]
    digest=$(sed -nE 's/^Root hash:[[:space:]]+([0-9a-f]{64})$/\1/p' verity.log)
    [[ $digest =~ ^[0-9a-f]{64}$ ]]
    dd if=verity-tree of="$image" oflag=seek_bytes seek="$tree_offset" conv=notrunc status=none
    dd if=verity-fec of="$image" oflag=seek_bytes seek="$fec_offset" conv=notrunc status=none
    printf '%s' "$digest" | xxd -r -p | dd of="$image" oflag=seek_bytes seek="$digest_offset" conv=notrunc status=none
    [[ $(stat -c %s "$image") == "$image_bytes" ]]
    avbtool verify_image --image "$image"
    printf '%s\n' "$digest" > "$part.digest"
}

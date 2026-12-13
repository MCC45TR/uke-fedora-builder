# SPDX-License-Identifier: MIT
# shellcheck shell=bash
# Internal functions for export-axion-gms-fastboot.sh. Generate only inside
# its private workspace. Both the retained recovery and boot are read-only.
avb_word() {
    od -An -v --endian=big -tu"$2" -j"$3" -N"$2" -- "$1" | tr -d ' '
}

# The original root is pinned as a descriptor donor. Re-encode it with the
# new child key. Update the unsigned descriptor block before requesting a
# signature. Keep the original properties, salts, flags and tree geometry.
prepare_gms_root() {
    local dir=$1 tool=$2 reference=$3 recovery=$4
    local draft=$dir/images/descriptor-set.img
    local pos end tag size offset length area name base n salt hash input bytes flags
    local -a changed=()
    [[ -f $reference && ! -L $reference && $(stat -c %s "$reference") == 8192 ]]
    head -c 8193 -- "$reference" > "$dir/reference"
    [[ $(digest "$dir/reference") == a86d360a5703b6e1d4f64955b6d7c4b0e1888a3d9dac608fef3cc92ffdb798e7 ]] ||
        fail 'Wrong December descriptor donor.'
    [[ $recovery =~ ^[a-f0-9]{64}$ && $(stat -Lc %s "$dir/images/recovery.img") == 104857600 &&
       $(digest "$dir/images/recovery.img") == "$recovery" ]] || fail 'Retained recovery digest or size mismatch.'
    "$tool" make_vbmeta_image --output "$dir/chain" --algorithm NONE \
        --chain_partition "vbmeta_system:1:$dir/child.avbpubkey"
    "$tool" make_vbmeta_image --output "$draft" --algorithm NONE --flags 0 \
        --include_descriptors_from_image "$dir/reference" --include_descriptors_from_image "$dir/chain"
    [[ $(head -c4 "$draft") == AVB0 && $(avb_word "$draft" 8 12) == 0 &&
       $(avb_word "$draft" 4 28) == 0 && $(avb_word "$draft" 4 120) == 0 ]]
    area=$(avb_word "$draft" 8 20)
    offset=$(avb_word "$draft" 8 96)
    length=$(avb_word "$draft" 8 104)
    [[ $area =~ ^[0-9]{1,4}$ && $offset == 0 && $length =~ ^[0-9]{1,4}$ ]]
    ((256 + area == $(stat -c %s "$draft") && length > 0 && length <= area && area <= 6300))
    pos=256
    end=$((pos+length))
    while ((pos < end)); do
        ((pos+16<=end))
        read -r tag size < <(od -An --endian=big -tu8 -N16 -j"$pos" "$draft")
        [[ $tag =~ ^[0124]$ && $size =~ ^[0-9]{1,4}$ ]]
        ((size>0 && size%8==0 && pos+16+size<=end))
        if [[ $tag == 1 || $tag == 2 ]]; then
            if [[ $tag == 1 ]]; then base=180; else base=132; fi
            ((size+16>=base))
            read -r n salt hash flags < <(od -An --endian=big -tu4 -N16 -j"$((pos+base-76))" "$draft")
            [[ $n =~ ^[1-9][0-9]?$ && $salt == 32 && $hash == 32 && $flags == 0 ]]
            ((base+n+salt+hash<=16+size))
            name=$(dd if="$draft" iflag=skip_bytes,count_bytes skip="$((pos+base))" count="$n" status=none)
            offset=$((pos+base+n))
            case "$tag:$name" in
                2:boot|2:recovery)
                    # Bind the complete approved partition, including padding.
                    # Never remove or regenerate an installed rescue footer.
                    input=$dir/images/$name.img
                    bytes=$(stat -Lc %s "$input")
                    if [[ $name == boot ]]; then [[ $bytes == 100663296 ]]; else [[ $bytes == 104857600 ]]; fi
                    hash=$({ dd if="$draft" iflag=skip_bytes,count_bytes skip="$offset" count=32 status=none
                            cat -- "$input"; } | sha256sum | cut -d ' ' -f1)
                    printf '%016x' "$bytes" | xxd -r -p |
                        dd of="$draft" bs=1 seek="$((pos+16))" conv=notrunc status=none
                    ;;
                1:odm|1:vendor|1:vendor_dlkm|1:system_dlkm)
                    if [[ $name == *_dlkm ]]; then input=$dir/dlkm.json; else input=$dir/logical.json; fi
                    hash=$(jq -er --arg file "$name.img" '.images[$file].verity_root_digest |
                        select(test("^[0-9a-f]{64}$") and (test("^0+$")|not))' "$input")
                    ;;
                2:init_boot|2:vendor_boot|2:dtbo) hash= ;;
                *) fail 'Unexpected direct AVB descriptor.' ;;
            esac
            if [[ -n $hash ]]; then
                printf '%s' "$hash" | xxd -r -p |
                    dd of="$draft" bs=1 seek="$((offset+32))" conv=notrunc status=none
                changed+=("$name")
            fi
        fi
        pos=$((pos+16+size))
    done
    printf '%s\n' "${changed[@]}" | sort | cmp -s - <(printf '%s\n' boot odm recovery system_dlkm vendor vendor_dlkm)
    # This checks only the proposed leaf hashes and the chain descriptor.
    # The real signed root is independently verified before export.
    "$tool" verify_image --image "$draft" --expected_chain_partition "vbmeta_system:1:$dir/child.avbpubkey" >&2
}

sign_gms_root() {
    local dir=$1 tool=$2 helper=$3
    local draft=$dir/images/descriptor-set.img result=$dir/images/vbmeta.img
    [[ ! -e $result && ! -L $result && -x $helper ]]
    "$tool" make_vbmeta_image --output "$result" --algorithm SHA256_RSA4096 \
        --key "$dir/root.pem" --signing_helper "$helper" --flags 0 --padding_size 8192 \
        --rollback_index 0 --rollback_index_location 0 --include_descriptors_from_image "$draft"
    [[ $(stat -c %s "$result") == 8192 && $(avb_word "$result" 4 28) == 2 &&
       $(avb_word "$result" 8 12) == 576 && $(avb_word "$result" 8 96) == 0 &&
       $(avb_word "$result" 8 104) == "$(avb_word "$draft" 8 104)" ]]
    cmp -n "$(avb_word "$draft" 8 104)" "$draft" "$result" 256 832
}

verify_gms_signing_inputs() {
    local dir=$1 stock=$2 boot=$1/images/boot.img child=$1/images/vbmeta_system.img
    local size ramdisk os header r1 r2 r3 r4 version image
    [[ $(head -c8 "$boot") == 'ANDROID!' && $(avb_word "$child" 4 28) == 2 &&
       $(avb_word "$child" 4 120) == 0 && $(avb_word "$child" 8 112) == 1 ]] ||
        fail 'Invalid boot or signed child header.'
    read -r size ramdisk os header r1 r2 r3 r4 version < <(od --endian=little -An -tu4 -w36 -j8 -N36 "$boot")
    [[ $ramdisk == 0 && $os == 570425768 && $header == 1584 && $version == 4 &&
       $r1 == 0 && $r2 == 0 && $r3 == 0 && $r4 == 0 && $(avb_word "$boot" 4 1580) == 0 &&
       $(od -An -tx1 -N4 -j4152 "$boot" | tr -d ' ') == 41524d64 ]] ||
        fail 'Require the bare shared ARM64 Image in the approved v4 header.'
    ((size>=64 && size<=100663296-4096))
    # Mirror the kernel's v4 producer. No appended ramdisk, command line,
    # extra signature or leftover footer may travel with the approved Image.
    [[ $(stat -Lc %s "$boot") == 100663296 &&
       $(stat -Lc %s "$dir/images/recovery.img") == 104857600 &&
       $(head -c8 "$dir/images/recovery.img") == 'ANDROID!' ]] || fail 'Unexpected boot or recovery layout.'
    cmp -s -i 44:0 -n 4052 "$boot" /dev/zero || fail 'Unexpected v4 command line or header padding.'
    cmp -s -i "$((4096+size)):0" -n "$((100663296-4096-size))" "$boot" /dev/zero ||
        fail 'Unexpected data after the common Image.'
    image=$(dd if="$boot" iflag=skip_bytes,count_bytes skip=4096 count="$size" bs=1M status=none |
            sha256sum | cut -d ' ' -f1)
    jq -e --arg image "$image" --slurpfile stock "$stock" --slurpfile m "$dir/kernel.json" \
        --slurpfile p "$dir/pair.json" '
        . as $i | $m[0].android_bootstrap as $a | $p[0].pins as $pins |
        $m[0].boot.kernel_sha256==$image and $p[0].image.common_image_sha256==$image and
        $pins.fastboot_sha256==$stock[0].fastboot_sha256 and $pins.profile_id==$stock[0].profile_id and
        $a.release_id==$m[0].release_id and $a.usb_udc=="a600000.ssusb" and
        $a.fstab_sha256=="06ae577f807947251cf7bb950cf6965091f3982166eff936e02c82b7f3366619" and
        ($a.first_stage_module_names as $names |
            ($names|type)=="array" and ($names|length)<=64 and ($names|unique|length)==($names|length) and
            all($names[];test("^[A-Za-z0-9_]{1,55}$")) and
            $names[0:9]==["dm_mod","dm_bufio","dm_verity","dm_snapshot","dm_default_key",
                          "phy_qcom_qmp_ufs","qcom_ice","ufs_qcom","qcomtee"] and
            (["erofs","fuse","system_heap","zram","qcom_stats","snd_rawmidi","usb_f_midi"]-$names)==[]) and
        ($a|has("ota_sha256")|not) and $a.storage_admission=="uke-separate-fedora-v1" and
        $a.metadata_encryption=="wrappedkey_v0" and $a.tee_driver=="qcomtee" and
        $a.persist_block_readonly==true and $a.snapshot_backend=="dm-snapshot" and
        $a.reference_vbmeta_system_sha256=="599addde0f0edd5b42a998094780975201443e8b63c6f580129620985ec624be" and
        ($stock[0].images|keys)==["dtbo.img","init_boot.img","product.img","system_ext.img","vendor_boot.img"] and
        all($stock[0].images|keys[]; . as $f | $stock[0].images[$f]==$i[$f])
    ' "$dir/inventory.json" >/dev/null || fail 'Refuse mismatched Image, stock companions or storage policy before signing.'
}

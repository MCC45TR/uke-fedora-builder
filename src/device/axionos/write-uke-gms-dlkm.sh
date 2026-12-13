# SPDX-License-Identifier: MIT
# Sourced by prepare-uke-gms-dlkm.sh inside a private per-image directory.
write_dlkm() {
    local part=$1 orig=$stock/$1.img dest=$work/result/$1.img
    local old=/lib/modules new=/lib/modules label=vendor_file
    local expected size fsbytes count item name
    read -r expected size fsbytes count < <(jq -er --arg p "$part" '
        .[$p]|[.sha256,.bytes,.filesystem_bytes,.stock_modules]|@tsv' "$lock")
    [[ -f $orig && ! -L $orig && $(stat -c %s "$orig") == "$size" && $(digest "$orig") == "$expected" ]] || fail stock
    if [[ $part == system_dlkm ]]; then
        old=/lib/modules/android16-6.1
        new=/lib/modules/$release
        label=system_dlkm_file
    fi
    printf 'u:object_r:%s:s0\0' "$label" > label
    cp --reflink=auto -- "$orig" "$part.img"
    [[ $(digest "$part.img") == "$expected" ]] || fail snapshot
    avbtool verify_image --image "$part.img" > stock.log 2>&1
    avbtool info_image --image "$part.img" > stock.info
    grep -Eq "^Original image size: +$fsbytes bytes$" stock.info
    grep -Eq "^ +Partition Name: +$part$" stock.info
    debugfs -R "ls -p $old" "$part.img" 2> debug.log | awk -F/ -v count="$count" '
        NF==0 || $6=="." || $6==".." {next}
        NF!=8 || $3!="100644" || $4!="0" || $5!="0" || seen[$6]++ {exit 1}
        $6~/^[A-Za-z0-9_+.-]+[.]ko$/ {n++}
        $6!~/^([A-Za-z0-9_+.-]+[.]ko|modules[.](alias|blocklist|dep|load|softdep))$/ {exit 1}
        {print $6}
        END{if(n!=count)exit 1}' > remove-list
    debugfs -R "ea_get -f old-context $old/modules.load security.selinux" "$part.img" 2>>debug.log
    cmp -s old-context label || fail context
    {
        printf 'set_current_time @%s\n' "$epoch"
        while read -r name; do printf 'rm %s/%s\n' "$old" "$name"; done < remove-list
        if [[ $old != "$new" ]]; then
            printf 'rmdir %s\nmkdir %s\nea_set -f label %s security.selinux\n' "$old" "$new" "$new"
            printf 'set_inode_field %s mode 040755\nset_inode_field %s uid 0\nset_inode_field %s gid 0\n' "$new" "$new" "$new"
        fi
        for item in flat/*; do
            name=$new/${item##*/}
            printf 'write %s %s\nea_set -f label %s security.selinux\n' "$item" "$name" "$name"
            printf 'set_inode_field %s mode 0100644\nset_inode_field %s uid 0\nset_inode_field %s gid 0\n' "$name" "$name" "$name"
        done
    } > edits
    debugfs -w -f edits "$part.img" >> debug.log 2>&1
    # Copy only allocated blocks, so removed vendor binaries are not shipped
    # in the free space. Preserve the existing AVB footer and FEC geometry.
    e2image -ra "$part.img" "$dest" > e2image.log 2>&1
    [[ $(stat -c %s "$dest") == "$fsbytes" ]] || fail filesystem
    dd if="$part.img" iflag=skip_bytes skip="$fsbytes" status=none >> "$dest"
    [[ $(stat -c %s "$dest") == "$size" ]] || fail partition
    e2fsck -fn "$dest" > fsck.log 2>&1
    [[ $(blkid -p -s UUID -o value "$orig") == "$(blkid -p -s UUID -o value "$dest")" ]] || fail uuid
    if [[ $old != "$new" ]]; then
        debugfs -R 'ls -p /lib/modules' "$dest" 2>>debug.log |
            awk -F/ 'NF && $6!="." && $6!=".." && $2!=0 {print $3,$4,$5,$6}' > parent
        printf '040755 0 0 %s\n' "$release" | cmp -s - parent || fail directory
    fi
    debugfs -R "ea_get -f dir-context $new security.selinux" "$dest" 2>>debug.log
    cmp -s label dir-context || fail context
    debugfs -R "ls -p $new" "$dest" 2>>debug.log | awk -F/ '
        NF==0 || $6=="." || $6==".." || ($2=="0" && $3=="000000" && $7=="0") {next}
        NF!=8 || $3!="100644" || $4!="0" || $5!="0" || seen[$6]++ {exit 1}
        {print $6}' | sort > written
    find flat -type f -printf '%f\n' | sort | cmp -s - written || fail membership
    for item in flat/*; do
        name=$new/${item##*/}
        debugfs -R "dump $name readback" "$dest" 2>>debug.log
        cmp -s "$item" readback || fail data
        debugfs -R "ea_get -f context $name security.selinux" "$dest" 2>>debug.log
        cmp -s label context || fail context
        unlink readback
        unlink context
    done
    for name in NOTICE.xml.gz build.prop fs_config_dirs fs_config_files; do
        debugfs -R "dump /etc/$name before" "$orig" 2>>debug.log
        debugfs -R "dump /etc/$name after" "$dest" 2>>debug.log
        cmp -s before after || fail metadata
        unlink before
        unlink after
    done
    refresh_verity "$dest" "$part" > avb.log 2>&1
    avbtool info_image --image "$dest" > result.info
    local mask='s/(Root Digest:[[:space:]]+)[a-f0-9]{64}$/\1/'
    sed -E "$mask" stock.info | cmp -s - <(sed -E "$mask" result.info) || fail descriptor
    jq -n --arg p "$part.img" --arg hash "$(digest "$dest")" --arg root "$(<"$part.digest")" \
        --arg modules "$(digest flat/modules.sha256)" --arg load "$(digest flat/modules.load)" \
        --argjson n "$(wc -l <flat/modules.load)" \
        '{($p):{sha256:$hash,verity_root_digest:$root,modules_sha256:$modules,
          modules_load_sha256:$load,module_count:$n}}' > receipt
    jq -c . receipt
}

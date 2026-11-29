#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host-only verification of the ChromeOS recovery layout with a pinned KERN-A.
set -Eeuo pipefail
export LC_ALL=C

fail() { printf 'ChromeOS recovery root: %s\n' "$*" >&2; exit 1; }
[[ $# == 4 && $1 =~ ^[a-f0-9]{64}$ ]] ||
    fail "usage: ${0##*/} TRUSTED_KERN_A_SHA256 KERN_A KERN_B ROOT_A"
expected=$1
shift
for image in "$@"; do
    [[ -f $image && ! -L $image && -s $image ]] || fail 'expected nonempty regular partition files'
done
kern_a=$(realpath -e -- "$1")
kern_b=$(realpath -e -- "$2")
root_a=$(realpath -e -- "$3")
[[ $(stat -c %s "$kern_a") -le 1073741824 && $(stat -c %s "$kern_b") -le 1073741824 ]] ||
    fail 'unsupported kernel partition size'
actual=$(sha256sum "$kern_a")
[[ ${actual%% *} == "$expected" ]] || fail 'KERN-A differs from the trusted recovery input'
futility vbutil_kernel --verify "$kern_a" >/dev/null || fail 'KERN-A body verification failed'
config_a=$(futility dump_kernel_config "$kern_a")
hash_arg='[[:space:]]kern_b_hash=([a-f0-9]{64})([[:space:]]|$)'
[[ " $config_a " == *' cros_recovery '* && $config_a =~ $hash_arg ]] || fail 'missing recovery KERN-B binding'
kern_b_hash=${BASH_REMATCH[1]}
actual=$(sha256sum "$kern_b")
[[ ${actual%% *} == "$kern_b_hash" ]] || fail 'KERN-B differs from the recovery kernel binding'
futility vbutil_kernel --verify "$kern_b" >/dev/null || fail 'KERN-B body verification failed'
config_b=$(futility dump_kernel_config "$kern_b")

# The recovery boot uses the installed kernel's verity descriptor for ROOT-A.
# Both data and tree refer to that same partition. ChromiumOS hashstart is
# in 512-byte sectors, while mainline verity uses block units in its table.
[[ " $config_b " == *' root=/dev/dm-0 '* && $config_b == *' dm="'* ]] || fail 'missing verified-root table'
table=${config_b#*' dm="'}
[[ $table == *'"'* && ${table#*'"'} != *' dm='* ]] || fail 'ambiguous verified-root table'
table=${table%%'"'*}
partition='PARTUUID=%U/PARTNROFF=1'
table_pattern="^1 vroot none ro 1,0 ([1-9][0-9]{0,9}) verity payload=$partition hashtree=$partition"
table_pattern+=' hashstart=([1-9][0-9]{0,9}) alg=sha256 root_hexdigest=([a-f0-9]{64}) salt=([a-f0-9]{64})$'
[[ $table =~ $table_pattern ]] || fail 'unsupported recovery verity descriptor'
sectors=${BASH_REMATCH[1]}
hashstart=${BASH_REMATCH[2]}
root_hash=${BASH_REMATCH[3]}
salt=${BASH_REMATCH[4]}
(( sectors == hashstart && sectors % 8 == 0 )) || fail 'verity data and tree boundary mismatch'
bytes=$((sectors * 512))
blocks=$((sectors / 8))
(( bytes + 4096 <= $(stat -c %s "$root_a") )) || fail 'verity tree starts outside ROOT-A'

veritysetup verify --no-superblock --format=0 --data-block-size=4096 --hash-block-size=4096 \
    --data-blocks="$blocks" --hash-offset="$bytes" --hash=sha256 --salt="$salt" "$root_a" "$root_a" "$root_hash" ||
    fail 'ROOT-A verity verification failed'
jq -n --argjson sectors "$sectors" --argjson blocks "$blocks" --arg root_hash "$root_hash" --arg salt "$salt" \
    --arg kern_a_sha256 "$expected" --arg kern_b_sha256 "$kern_b_hash" '
    {schema_version:1,source:"chromeos-recovery",kernel_a_sha256:$kern_a_sha256,kernel_b_sha256:$kern_b_sha256,
     verified_partition:"ROOT-A",target:"verity",format:0,hash_algorithm:"sha256",data_block_bytes:4096,
     hash_block_bytes:4096,data_sectors:$sectors,data_blocks:$blocks,hash_start_block:$blocks,
     root_hash:$root_hash,salt:$salt}'

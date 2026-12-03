#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Reclaim large cached Git blobs after a private Repo project is checked out.
set -Eeuo pipefail
export LC_ALL=C GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 GIT_ALLOW_PROTOCOL= GIT_OPTIONAL_LOCKS=0
umask 077
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

fail() { printf 'AxionOS project storage: %s\n' "$*" >&2; exit 1; }
[[ $# == 5 && $5 =~ ^[1-9][0-9]{0,14}$ ]] ||
    fail 'expected CHECKOUT FULL_PROJECT_INVENTORY REPO_EXPORT_DESTINATIONS PROJECT_PATH RESERVE_BYTES'
checkout=$(realpath -e -- "$1")
inventory=$2
export_destinations=$3
path=$4
reserve=$5
[[ -f $inventory && -f $export_destinations ]] || fail 'missing project or export inventory'
row=$(awk -F'\t' -v path="$path" '$1 == path {print; n++} END {if (n != 1) exit 1}' "$inventory")
IFS=$'\t' read -r project name commit <<< "$row"
safe_path() { [[ $1 =~ ^[A-Za-z0-9_.+-]+(/[A-Za-z0-9_.+-]+)*$ && /${1}/ != */../* && /${1}/ != */./* ]]; }
safe_path "$project" && safe_path "$name" && [[ $project != .repo && $project != .repo/* && $commit =~ ^[0-9a-f]{40}$ ]] || fail 'invalid project identity'
count=$(awk -F'\t' -v name="$name" '$2 == name {n++} END {print n+0}' "$inventory")
[[ $count == 1 ]] || exit 0
# Repo may place another Git project or a copy/link output inside this tree.
# Leave those stores intact and let the complete-platform verifier check them.
if awk -F'\t' -v prefix="$project/" 'index($1, prefix) == 1 {found=1} END {exit !found}' \
    "$inventory" "$export_destinations"; then
    exit 0
fi

worktree=$checkout/$project
gitdir=$checkout/.repo/projects/$project.git
store=$checkout/.repo/project-objects/$name.git
objects=$store/objects
[[ $(realpath -e -- "$worktree") == "$worktree" && $(realpath -e -- "$gitdir") == "$gitdir" &&
   $(realpath -e -- "$store") == "$store" && $(realpath -e -- "$objects") == "$objects" &&
   $(realpath -e -- "$gitdir/objects") == "$objects" ]] || fail "unexpected Repo object store for $project"
[[ ! -e $objects/info/alternates && ! -L $objects/info/alternates ]] || exit 0
git_at() {
    git -C "$worktree" -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.untrackedCache=false \
        -c core.filemode=true -c core.symlinks=true "$@"
}
[[ $(git_at rev-parse --show-toplevel) == "$worktree" &&
   $(git_at rev-parse --absolute-git-dir) == "$gitdir" &&
   $(git_at rev-parse --verify 'HEAD^{commit}') == "$commit" ]] || fail "unexpected HEAD for $project"

read -r original_kib _ < <(du -sk -- "$objects")
((original_kib >= 16384)) || exit 0
scratch=$(mktemp -d -- "$store/.uke-compact.XXXXXXXX")
staged=$scratch/objects
mkdir -p -- "$staged/pack" "$staged/info"
committed=0
staged_identity=$(stat -c '%d:%i' -- "$staged")
cleanup() {
    local status=$?
    if ((committed == 0)) && [[ $(stat -c '%d:%i' -- "$objects") == "$staged_identity" ]]; then
        if ! mv -T --exchange --no-copy -- "$objects" "$staged"; then
            printf 'AxionOS project storage: original objects retained at %s\n' "$staged" >&2
            return 1
        fi
    fi
    find "$scratch" -depth -delete
    return "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

check_tree() {
    git_at ls-files -v | awk '/^[a-zS] / {exit 1}' || fail "hidden tracked inputs in $project"
    git_at status --porcelain=v1 -z --untracked-files=all --ignored=matching --ignore-submodules=none > "$scratch/status"
    [[ ! -s $scratch/status ]] || fail "incomplete or dirty checkout in $project"
}
check_tree
git_at ls-tree -r -z --full-tree "$commit" > "$scratch/tree"
if grep -zq '^160000 ' "$scratch/tree"; then exit 0; fi

# Budget the replacement pack while the complete original is still on disk.
# Raw retained bytes, deflate overhead and space for pack entries/indices and
# the checkout verifiers bound the temporary storage independently of savings.
estimated=$(git_at rev-list --objects --all --reflog --no-object-names --filter=blob:limit=1m |
    git_at cat-file --batch-check='%(objectsize)' |
    awk '/^[0-9]+$/ {size += $1 + int($1/1000) + 512; next} {exit 1}
        END {printf "%.0f\n",size+67108864}')
read -r block blocks < <(stat -f -c '%S %a' -- "$store")
if ((block * blocks < reserve + estimated)); then
    printf 'Retained original Git objects for %s because the replacement would consume its build reserve\n' "$project"
    exit 0
fi

# Keep all commit and tree objects plus small source blobs. The complete
# checked-out files remain in place. Never let Git fetch back missing blobs.
pack=$(git_at pack-objects --all --reflog --revs --filter=blob:limit=1m "$staged/pack/pack" </dev/null)
[[ $pack =~ ^[0-9a-f]{40}$ ]] || fail "invalid filtered pack for $project"
touch -- "$staged/pack/pack-$pack.promisor"
git_at verify-pack "$staged/pack/pack-$pack.idx"
read -r staged_kib _ < <(du -sk -- "$staged")
((original_kib - staged_kib >= 8192)) || exit 0

check_staged_tree() {
    [[ $(git_at rev-parse --verify 'HEAD^{commit}') == "$commit" ]] || fail "lost pinned HEAD for $project"
    git_at ls-tree -r -z --full-tree "$commit" | cmp -s -- "$scratch/tree" - || fail "lost pinned tree for $project"
    check_tree
}
GIT_OBJECT_DIRECTORY="$staged" check_staged_tree

# Compare the pinned tree with both object inventories. Independently bind every
# evicted blob to the full bytes and mode of its retained checkout file.
while IFS= read -r -d '' entry; do
    metadata=${entry%%$'\t'*}
    read -r mode type oid <<< "$metadata"
    [[ $type == blob && $oid =~ ^[0-9a-f]{40}$ ]] || fail "invalid leaf in $project"
    printf '%s\n' "$oid"
done < "$scratch/tree" > "$scratch/blob-ids"
git_at cat-file --batch-check < "$scratch/blob-ids" > "$scratch/original"
GIT_OBJECT_DIRECTORY="$staged" git_at cat-file --batch-check < "$scratch/blob-ids" > "$scratch/filtered"
exec {original_fd}< "$scratch/original"
exec {filtered_fd}< "$scratch/filtered"
evicted=0
while IFS= read -r -d '' entry; do
    metadata=${entry%%$'\t'*}
    file="$worktree/${entry#*$'\t'}"
    read -r mode type oid <<< "$metadata"
    read -r prior_id prior_type prior_size <&"$original_fd"
    read -r next_id next_type next_size <&"$filtered_fd"
    [[ $prior_id == "$oid" && $prior_type == blob && $prior_size =~ ^[0-9]+$ &&
       $next_id == "$oid" ]] || fail "invalid blob inventory in $project"
    if [[ $next_type == blob && $next_size == "$prior_size" ]]; then continue; fi
    [[ $next_type == missing && $prior_size -ge 1048576 ]] || fail "unexpectedly missing blob in $project"
    case $mode in
        100644|100755)
            [[ -f $file && ! -L $file ]] || fail "missing regular checkout file in $project"
            bits=$(stat -c '%f' -- "$file")
            if [[ $mode == 100755 ]]; then
                ((16#$bits & 0100)) || fail "changed executable mode in $project"
            else
                ((!(16#$bits & 0100))) || fail "changed executable mode in $project"
            fi
            checked=$(git_at hash-object --no-filters -- "$file")
            ;;
        120000)
            [[ -L $file ]] || fail "missing checkout symlink in $project"
            checked=$(readlink -n -- "$file" | git_at hash-object --stdin)
            ;;
        *) fail "unsupported checkout mode in $project" ;;
    esac
    [[ $checked == "$oid" ]] || fail "working-tree bytes do not match evicted object in $project"
    ((++evicted))
done < "$scratch/tree"
! read -r trailing <&"$original_fd" && ! read -r trailing <&"$filtered_fd" ||
    fail "wrong blob inventory length in $project"
exec {original_fd}<&-
exec {filtered_fd}<&-
((evicted > 0)) || exit 0
mv -T --exchange --no-copy -- "$objects" "$staged" || fail "could not exchange objects for $project"
check_staged_tree
committed=1
printf 'Compacted %s Git objects from %s KiB to %s KiB after checking %s retained files\n' \
    "$project" "$original_kib" "$staged_kib" "$evicted"

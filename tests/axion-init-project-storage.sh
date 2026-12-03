#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077
here=$(cd -- "$(dirname -- "$0")/.." && pwd)
helper=$here/src/device/axionos/compact-uke-init-project.sh
tmp=$(mktemp -d)
trap 'find "$tmp" -depth -delete' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=
head -c 9437184 /dev/urandom > "$tmp/input"
head -c 9437184 /dev/urandom > "$tmp/executable"

fixture() {
    checkout=$tmp/$1
    project=$checkout/native/project
    gitdir=$checkout/.repo/projects/native/project.git
    objects=$checkout/.repo/project-objects/test/project.git/objects
    mkdir -p -- "$project" "${gitdir%/*}" "${objects%/*}"
    git init -q --object-format=sha1 --separate-git-dir="$gitdir" "$project"
    git -C "$project" config user.name Test
    git -C "$project" config user.email test@example.invalid
    git -C "$project" remote add origin https://example.invalid/project
    install -m644 -- "$tmp/input" "$project/large file"
    install -m755 -- "$tmp/executable" "$project/executable"
    printf 'tracked source\n' > "$project/Android.bp"
    ln -s -- Android.bp "$project/relative"
    git -C "$project" add -- .
    git -C "$project" commit -qm pinned
    git -C "$project" repack -ad
    mv -T -- "$gitdir/objects" "$objects"
    ln -s -- "$objects" "$gitdir/objects"
    oid=$(git -C "$project" rev-parse HEAD)
    large_oid=$(git -C "$project" rev-parse 'HEAD:large file')
    inventory=$checkout/.repo/full.tsv
    exports=$checkout/.repo/exports
    : > "$exports"
    printf 'native/project\ttest/project\t%s\n' "$oid" > "$inventory"
    git -C "$project" ls-tree -r -z --full-tree HEAD > "$checkout/.repo/initial-tree"
    identity=$(stat -c '%d:%i' -- "$objects")
}

run_helper() { bash "$helper" "$checkout" "$inventory" "$exports" native/project "${1:-1}"; }
check_old() {
    [[ $(stat -c '%d:%i' -- "$objects") == "$identity" ]]
    git -C "$project" cat-file -e "$large_oid"
}
check_new() {
    [[ $(git -C "$project" rev-parse 'HEAD^{commit}') == "$oid" ]]
    git -C "$project" ls-tree -r -z --full-tree HEAD | cmp - "$checkout/.repo/initial-tree"
    [[ -z $(git -C "$project" status --porcelain=v1 --untracked-files=all --ignored=matching) ]]
    [[ ! -x $project/large\ file && -x $project/executable ]]
    test -L "$project/relative"
    cmp -- "$tmp/input" "$project/large file"
    cmp -- "$tmp/executable" "$project/executable"
    [[ $(git -C "$project" show HEAD:Android.bp) == 'tracked source' ]]
    ! git -C "$project" cat-file -e "$large_oid"
}

fixture complete
run_helper | tee "$tmp/complete.log"
grep -qF 'after checking 2 retained files' "$tmp/complete.log"
check_new

fixture shared
other=$checkout/other/project
other_git=$checkout/.repo/projects/other/project.git
mkdir -p -- "$other" "${other_git%/*}"
git init -q --object-format=sha1 --separate-git-dir="$other_git" "$other"
rmdir -- "$other_git/objects/info" "$other_git/objects/pack" "$other_git/objects"
ln -s -- "$objects" "$other_git/objects"
git -C "$other" checkout -q --detach "$oid"
printf 'other/project\ttest/project\t%s\n' "$oid" >> "$inventory"
run_helper
check_old
[[ -z $(git -C "$other" status --porcelain=v1 --untracked-files=all) ]]
git -C "$other" cat-file -e "$large_oid"

fixture nested
mkdir -- "$project/other"
printf 'native/project/other\ttest/child\t%s\n' "$oid" >> "$inventory"
printf 'nested project file\n' > "$project/other/untracked"
run_helper
check_old

fixture export
printf 'native/project/exported\n' > "$exports"
printf 'repo export file\n' > "$project/exported"
run_helper
check_old

fixture wrong-mode
chmod 0644 -- "$project/executable"
if run_helper > "$tmp/mode.log" 2>&1; then exit 1; fi
grep -qF 'incomplete or dirty checkout' "$tmp/mode.log"
check_old

fixture missing
rm -- "$project/large file"
if run_helper > "$tmp/missing.log" 2>&1; then exit 1; fi
grep -qF 'incomplete or dirty checkout' "$tmp/missing.log"
check_old

fixture reserve
run_helper 999999999999999 | grep -qF 'replacement would consume its build reserve'
check_old

fixture exchange-refusal
mkdir -- "$tmp/mv-bin"
cat > "$tmp/mv-bin/mv" <<'SH'
#!/bin/bash
exit 42
SH
chmod 700 "$tmp/mv-bin/mv"
if PATH="$tmp/mv-bin:$PATH" run_helper > "$tmp/exchange.log" 2>&1; then exit 1; fi
grep -qF 'could not exchange objects' "$tmp/exchange.log"
check_old

fixture verification-refusal
mkdir -- "$tmp/git-bin"
export ORIGINAL_PACK
ORIGINAL_PACK=$(find "$objects/pack" -name '*.pack' -print -quit)
cat > "$tmp/git-bin/git" <<'SH'
#!/bin/bash
if [[ " $* " == *' status '* && -z ${GIT_OBJECT_DIRECTORY:-} && ! -f $ORIGINAL_PACK ]]; then
    printf 'forced post-exchange status failure\n' >&2
    exit 1
fi
exec /usr/bin/git "$@"
SH
chmod 700 "$tmp/git-bin/git"
if PATH="$tmp/git-bin:$PATH" run_helper > "$tmp/rollback.log" 2>&1; then exit 1; fi
grep -qF 'forced post-exchange status failure' "$tmp/rollback.log"
check_old

printf 'Verified filtered Repo storage, shared-store refusal, resource reserve, and atomic rollback.\n'

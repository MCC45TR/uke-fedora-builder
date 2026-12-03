#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Verify the complete locked AxionOS platform before applying build patches.
set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'AxionOS platform verification: %s\n' "$*" >&2; exit 1; }
[[ $# == 4 ]] || {
    printf 'Usage: %s CHECKOUT LOCK_XML LOCK_SHA256 NEW_MANIFEST\n' "${0##*/}" >&2
    exit 64
}
[[ -d $1 && ! -L $1 && -f $2 && ! -L $2 && $3 =~ ^[0-9a-f]{64}$ && ! -e $4 && ! -L $4 ]] ||
    fail 'expected a checkout, an independently pinned regular lock and a new output path'
checkout=$(realpath -e -- "$1")
lock=$(realpath -e -- "$2")
lock_sha256=$3
output=$(realpath -m -- "$4")
[[ $checkout != / && $output != "$checkout/"* && -d ${output%/*} ]] || fail 'keep the output outside the checkout'
repodir=$checkout/.repo
repo=$repodir/repo
manifests=$repodir/manifests.git
repo_commit=d27d6829a84f488b7253ea693dcc429076c33914
repo_origin=https://gerrit.googlesource.com/git-repo
manifest_origin=https://github.com/AxionAOSP/android.git

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
    GIT_NAMESPACE GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_REPLACE_REF_BASE \
    PYTHONPATH PYTHONHOME PYTHONSAFEPATH
export GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 \
    GIT_ALLOW_PROTOCOL= GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null REPO_TRACE=0

local_git() {
    git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.untrackedCache=false \
        -c core.filemode=true -c core.symlinks=true "$@"
}

[[ $(realpath -e -- "$repo") == "$repo" && $(realpath -e -- "$manifests") == "$manifests" ]] ||
    fail 'missing or redirected Repo metadata'
repo_status=$(local_git -C "$repo" status --porcelain --untracked-files=all)
[[ $(local_git -C "$repo" rev-parse --show-toplevel) == "$repo" &&
   $(local_git -C "$repo" rev-parse --verify 'HEAD^{commit}') == "$repo_commit" &&
   $(local_git -C "$repo" remote get-url --all origin) == "$repo_origin" &&
   -z $repo_status ]] || fail 'Repo v2.67 checkout does not match its pin'
[[ $(local_git --git-dir="$manifests" remote get-url --all origin) == "$manifest_origin" ]] ||
    fail 'manifest origin does not resolve relative fetch URLs to the pinned repository host'

work=$(mktemp -d "${output%/*}/.axion-platform.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cp -- "$lock" "$work/lock.xml"
actual=$(sha256sum < "$work/lock.xml")
[[ ${actual%% *} == "$lock_sha256" ]] || fail 'canonical lock digest mismatch'
mkdir -- "$work/repo"
# Run source archived from the pinned object, free of local imports or bytecode caches.
local_git -C "$repo" archive --format=tar "$repo_commit" | tar -xf - -C "$work/repo"
repo_manifest() {
    (cd -- "$checkout"; python3 -B -s "$work/repo/main.py" --repo-dir="$repodir" \
        --wrapper-version=2.65 --wrapper-path="$work/repo/repo" -- manifest "$@")
}
check_xml() {
    local document=$1
    if grep -Eq '<![[:space:]]*(DOCTYPE|ENTITY)' "$work/$document.xml"; then fail 'unexpected XML declaration'; fi
    [[ $(xmllint --nonet --xpath 'count(/manifest)' "$work/$document.xml") == 1 ]] || fail 'expected a manifest document'
    [[ $(xmllint --nonet --xpath 'count(/manifest/*[not(self::remote or self::default or self::project or self::contactinfo)] | /manifest/project/*[not(self::linkfile or self::copyfile or self::annotation)])' "$work/$document.xml") == 0 ]] ||
        fail 'unsupported directive in the rendered manifest'
}
repo_manifest -o "$work/active.xml"
for document in lock active; do
    check_xml "$document"
    xmllint --nonet --noblanks --c14n "$work/$document.xml" > "$work/$document.c14n"
done
cmp -s -- "$work/lock.c14n" "$work/active.c14n" || fail 'effective Repo manifest differs from the canonical lock'
repo_manifest -r -o "$work/heads.xml"
check_xml heads

# Compare the complete project set with the lock, regardless of active Repo
# groups. The Linux lock excludes the upstream notdefault Darwin projects.
# Repo can annotate upstream or destination branches differently in a HEAD report.
cat > "$work/inventory.xsl" <<'XSL'
<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
  <xsl:output method="text"/>
  <xsl:param name="mode"/>
  <xsl:key name="remote" match="manifest/remote" use="@name"/>
  <xsl:template match="/manifest">
    <xsl:for-each select="project">
      <xsl:variable name="path"><xsl:choose><xsl:when test="@path"><xsl:value-of select="@path"/></xsl:when><xsl:otherwise><xsl:value-of select="@name"/></xsl:otherwise></xsl:choose></xsl:variable>
      <xsl:variable name="remote"><xsl:choose><xsl:when test="@remote"><xsl:value-of select="@remote"/></xsl:when><xsl:otherwise><xsl:value-of select="../default/@remote"/></xsl:otherwise></xsl:choose></xsl:variable>
      <xsl:variable name="origin" select="key('remote', string($remote))"/>
      <xsl:choose>
        <xsl:when test="$mode = 'projects'">
          <xsl:value-of select="$path"/><xsl:text>&#9;</xsl:text><xsl:value-of select="@name"/><xsl:text>&#9;</xsl:text>
          <xsl:value-of select="@revision"/><xsl:text>&#9;</xsl:text><xsl:value-of select="$remote"/><xsl:text>&#9;</xsl:text>
          <xsl:value-of select="$origin/@fetch"/><xsl:text>&#9;</xsl:text>
          <xsl:choose><xsl:when test="$origin/@alias"><xsl:value-of select="$origin/@alias"/></xsl:when><xsl:otherwise><xsl:value-of select="$remote"/></xsl:otherwise></xsl:choose><xsl:text>&#10;</xsl:text>
        </xsl:when>
        <xsl:otherwise>
          <xsl:for-each select="copyfile|linkfile">
            <xsl:value-of select="name()"/><xsl:text>&#9;</xsl:text><xsl:value-of select="$path"/><xsl:text>&#9;</xsl:text>
            <xsl:value-of select="@src"/><xsl:text>&#9;</xsl:text><xsl:value-of select="@dest"/><xsl:text>&#10;</xsl:text>
          </xsl:for-each>
        </xsl:otherwise>
      </xsl:choose>
    </xsl:for-each>
  </xsl:template>
</xsl:stylesheet>
XSL
inventory() { xsltproc --nonet --novalid --stringparam mode "$1" "$work/inventory.xsl" "$work/$2.xml" | sort; }
inventory projects lock > "$work/projects"
inventory projects heads > "$work/heads"
[[ -s $work/projects ]] || fail 'the lock contains no projects'
cmp -s -- "$work/projects" "$work/heads" || fail 'Repo HEAD report is incomplete or differs from pinned project identities'

valid_path() { [[ $1 =~ ^[A-Za-z0-9_.+-]+(/[A-Za-z0-9_.+-]+)*$ && /$1/ != */../* && /$1/ != */./* ]]; }
declare -A projects=() generated=()
while IFS=$'\t' read -r path name revision remote fetch alias; do
    valid_path "$path" && valid_path "$name" && [[ $path != .repo && $path != .repo/* &&
        $revision =~ ^[0-9a-f]{40}$ && $remote =~ ^[A-Za-z0-9_.-]+$ && $alias =~ ^[A-Za-z0-9_.-]+$ &&
        -n $fetch && ! -v projects[$path] ]] || fail 'invalid or duplicate project identity'
    projects[$path]=1
done < "$work/projects"
[[ ${#projects[@]} == "$(xmllint --nonet --xpath 'count(/manifest/project)' "$work/lock.xml")" ]] ||
    fail 'the full project inventory could not be read'
if [[ -e $repodir/project.list || -L $repodir/project.list ]]; then
    [[ -f $repodir/project.list && ! -L $repodir/project.list ]] || fail 'invalid Repo project list'
    sort -- "$repodir/project.list" > "$work/checked-out-projects"
    cut -f1 "$work/projects" | cmp -s -- "$work/checked-out-projects" - ||
        fail 'Repo recorded projects outside the locked checkout or failed to record all locked projects'
fi

# Repo projects may nest and may export verified files into other worktrees.
inventory exports lock > "$work/exports"
while IFS=$'\t' read -r kind path source dest; do
    valid_path "$source" && valid_path "$dest" && [[ $dest != .repo && $dest != .repo/* &&
        -v projects[$path] && ! -v generated[$dest] ]] || fail 'invalid or duplicate Repo file export'
    source=$(realpath -e -- "$checkout/$path/$source")
    [[ $source == "$checkout/$path/"* ]] || fail "export source escapes $path"
    target=$checkout/$dest
    [[ $(realpath -e -- "${target%/*}") == "${target%/*}" ]] || fail "export parent is redirected: $dest"
    case $kind in
        linkfile) [[ -L $target && $(realpath -e -- "$target") == "$source" ]] || fail "unexpected Repo link: $dest" ;;
        copyfile) [[ -f $source && -f $target && ! -L $target ]] && cmp -s -- "$source" "$target" || fail "unexpected Repo copy: $dest" ;;
        *) fail 'unexpected Repo file export' ;;
    esac
    generated[$dest]=1
done < "$work/exports"

# Soong also scans the workspace root and directories between Repo projects.
# Admit only project paths, their ancestors and verified Repo exports.
declare -A containers=()
for path in "${!projects[@]}" "${!generated[@]}"; do
    while [[ $path == */* ]]; do
        path=${path%/*}
        containers[$path]=1
    done
done
check_platform_tree() {
    local dir=$1 item path
    local -a entries=("$dir"/*)
    for item in "${entries[@]}"; do
        path=${item#"$checkout/"}
        valid_path "$path" || fail "invalid platform path: $path"
        if [[ $path == .repo || -v projects[$path] || -v generated[$path] ]]; then continue; fi
        [[ -v containers[$path] && -d $item && ! -L $item ]] || fail "unexpected platform input: $path"
        check_platform_tree "$item"
    done
}
shopt -s dotglob nullglob
check_platform_tree "$checkout"
shopt -u dotglob nullglob

while IFS=$'\t' read -r path name revision remote fetch alias; do
    dir=$checkout/$path
    [[ $(realpath -e -- "$dir") == "$dir" && $(local_git -C "$dir" rev-parse --show-toplevel) == "$dir" ]] ||
        fail "missing or redirected project: $path"
    [[ $(local_git -C "$dir" rev-parse --verify 'HEAD^{commit}') == "$revision" ]] || fail "unexpected HEAD: $path"
    case $fetch in
        ..) base=https://github.com ;;
        https://*|ssh://*) base=${fetch%/} ;;
        *) fail "unsupported fetch URL for $path" ;;
    esac
    expected=$base/$name
    [[ $(local_git -C "$dir" config --local --get-all "remote.$alias.url") == "$expected" &&
       $(local_git -C "$dir" remote get-url --all "$alias") == "$expected" ]] || fail "unexpected project remote: $path"
    local_git -C "$dir" ls-files -v | awk '/^[a-zS] / { unsafe=1 } END { exit unsafe }' ||
        fail "working tree index hides files: $path"
    local_git -C "$dir" status --porcelain=v1 -z --untracked-files=all --ignored=matching --ignore-submodules=none > "$work/status"
    while IFS= read -r -d '' change; do
        code=${change:0:2}
        [[ $code == '??' || $code == '!!' ]] || fail "dirty project: $path"
        relative=${change:3}
        relative=${relative%/}
        valid_path "$relative" || fail "unexpected path in project: $path"
        full=$path/$relative
        if [[ -v generated[$full] ]]; then continue; fi
        while [[ $full != "$path" && ! -v projects[$full] ]]; do full=${full%/*}; done
        [[ $full != "$path" ]] || fail "untracked or ignored input in project: $path"
    done < "$work/status"
done < "$work/projects"

# Publish the canonical bytes, with no partially validated output on failure.
current=$(sha256sum < "$lock")
[[ ${current%% *} == "$lock_sha256" ]] || fail 'canonical lock changed during verification'
chmod 0444 -- "$work/lock.xml"
ln -T -- "$work/lock.xml" "$output"
printf 'Verified %s AxionOS projects against %s\n' "${#projects[@]}" "$lock_sha256"

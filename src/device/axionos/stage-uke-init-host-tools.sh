#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the sealed native ARM64 tool inputs for the AxionOS init producer.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ $# == 4 && -f $1 && -d $2 && -d $3 && ! -e $4 && ! -L $4 ]] || {
    printf 'Usage: %s NATIVE_HOST_LOCK SUPPLEMENTAL_GIT_REPOS JAVA_INPUTS NEW_OUTPUT\n' "${0##*/}" >&2
    exit 64
}

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

sha256() {
    local checksum
    checksum=$(sha256sum < "$1")
    printf '%s\n' "${checksum%% *}"
}

verify_sha256() {
    local file=$1 expected=$2
    [[ $(sha256 "$file") == "$expected" ]] || fail "SHA-256 mismatch for ${file##*/}"
}

safe_path() {
    local path=$1
    [[ -n $path && $path != /* && $path != *[[:cntrl:]]* && $path != *\\* &&
       /$path/ != */../* && /$path/ != */./* && /$path/ != */.git/* && /$path/ != *//* ]]
}

verify_link() {
    local root=$1 path=$2 target resolved
    target=$(readlink -n -- "$path" && printf '\001')
    target=${target%$'\001'}
    [[ -n $target && $target != /* && $target != *[[:cntrl:]]* ]] || fail "Invalid symbolic link: ${path#"$root/"}"
    resolved=$(realpath -m -- "${path%/*}/$target")
    [[ $resolved == "$root" || $resolved == "$root/"* ]] || fail "Symbolic link leaves its tool directory: ${path#"$root/"}"
}

git_root=$(realpath -e -- "$2")
java_root=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
work=$(mktemp -d -- "${output}.work.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
result=$work/result
lock=$work/lock.json
cp -- "$1" "$lock"
mkdir -- "$result"

# Git reads its local object store only. A partial clone with missing inputs fails.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL= GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=0

jq -e '
    def commit: type == "string" and test("^[0-9a-f]{40}$");
    def digest: type == "string" and test("^[0-9a-f]{64}$");
    def tool($id; $root; $destination):
        .id == $id and .source_path == $root and .destination == $destination;
    .schema_version == 1 and .host_architecture == "aarch64"
    and ([.supplemental_toolchains[].id] | sort) == ["clang-arm64", "go-arm64", "rust-arm64"]
    and all(.supplemental_toolchains[];
        (.commit | commit) and (.tree_oid | commit) and (.git_url | startswith("https://android.googlesource.com/platform/prebuilts/"))
        and (tool("go-arm64"; "."; "prebuilts/go/linux-arm64")
            or tool("clang-arm64"; "clang-r584948b"; "prebuilts/clang/host/linux-arm64/clang-r584948b")
            or tool("rust-arm64"; "1.95.0"; "prebuilts/uke-init-rust/linux-arm64/1.95.0"))
        and all(.objects[]; (.git_oid | commit) and (.sha256 == null or (.sha256 | digest))))
    and (.worker_java | .architecture == "aarch64" and .os == "linux" and .libc == "glibc"
        and .selector == "OVERRIDE_ANDROID_JAVA_HOME" and .destination == "prebuilts/uke-init-jdk"
        and (.version | test("^jdk-21(\\.[0-9]+){2,3}\\+[0-9]+$"))
        and (.asset_name | test("^OpenJDK21U-jdk_aarch64_linux_hotspot_[0-9._]+\\.tar\\.gz$"))
        and (.compressed_bytes | type == "number" and . > 0 and . == floor)
        and (.sha256 | digest) and (.detached_signature_sha256 | digest) and (.signing_key_sha256 | digest)
        and (.signing_primary_fingerprint | test("^[A-F0-9]{40}$")))
' "$lock" > /dev/null || fail 'The native host lock does not match the supported AxionOS tool layout'

verify_git_tree() {
    local repository=$1 tree=$2 directory=$3
    local record metadata name expected_mode expected_type expected_blob path actual_blob
    local expected_paths=$work/git-paths expected_blobs=$work/git-blobs hash_paths=$work/hash-paths
    : > "$expected_paths"
    : > "$expected_blobs"
    : > "$hash_paths"
    git -C "$repository" ls-tree -rz "$tree" > "$work/git-tree"
    while IFS= read -r -d '' record; do
        metadata=${record%%$'\t'*}
        name=${record#*$'\t'}
        safe_path "$name" || fail "Unexpected Git path: $name"
        read -r expected_mode expected_type expected_blob <<< "$metadata"
        [[ $expected_type == blob ]] || fail "Unexpected Git entry type for $name"
        path=$directory/$name
        printf '%s\n' "$name" >> "$expected_paths"
        case "$expected_mode" in
            100644|100755)
                [[ -f $path && ! -L $path ]] || fail "Missing regular file from Git tree: $name"
                if [[ $expected_mode == 100755 ]]; then
                    [[ -x $path ]] || fail "Missing executable permission: $name"
                else
                    [[ ! -x $path ]] || fail "Unexpected executable permission: $name"
                fi
                printf '%s\n' "$path" >> "$hash_paths"
                printf '%s\n' "$expected_blob" >> "$expected_blobs"
                ;;
            120000)
                [[ -L $path ]] || fail "Missing symbolic link from Git tree: $name"
                verify_link "$directory" "$path"
                actual_blob=$(readlink -n -- "$path" | git hash-object --stdin)
                [[ $actual_blob == "$expected_blob" ]] || fail "Git symbolic link mismatch: $name"
                ;;
            *) fail "Unsupported Git mode for $name" ;;
        esac
    done < "$work/git-tree"
    sort -o "$expected_paths" "$expected_paths"
    find "$directory" \( -type f -o -type l \) -printf '%P\n' | sort > "$work/staged-paths"
    cmp -s -- "$expected_paths" "$work/staged-paths" || fail 'Staged Git paths differ from the pinned tree'
    git hash-object --no-filters --stdin-paths < "$hash_paths" > "$work/staged-blobs"
    cmp -s -- "$expected_blobs" "$work/staged-blobs" || fail 'Staged Git bytes differ from the pinned tree'
}

stage_git_toolchain() {
    local row=$1 id repository commit source_path tree actual_tree actual_commit directory
    local object_record name git_oid git_mode expected_mode expected_digest actual_digest path
    id=$(jq -er '.id' <<< "$row")
    repository=$git_root/$id
    [[ -d $repository && $(realpath -e -- "$repository") == "$repository" ]] || fail "Missing local Git repository for $id"
    commit=$(jq -er '.commit' <<< "$row")
    source_path=$(jq -er '.source_path' <<< "$row")
    tree=$(jq -er '.tree_oid' <<< "$row")
    directory=$result/$(jq -er '.destination' <<< "$row")
    actual_commit=$(git -C "$repository" cat-file commit "$commit" | git hash-object -t commit --stdin) || fail "Missing pinned commit for $id"
    [[ $actual_commit == "$commit" ]] || fail "Local Git commit identity mismatch for $id"
    if [[ $source_path == . ]]; then
        actual_tree=$(git -C "$repository" rev-parse --verify "$commit^{tree}")
    else
        actual_tree=$(git -C "$repository" rev-parse --verify "$commit:$source_path")
    fi
    [[ $actual_tree == "$tree" && $(git -C "$repository" cat-file -t "$tree") == tree ]] || fail "Local Git subtree identity mismatch for $id"
    [[ $(git -C "$repository" cat-file tree "$tree" | git hash-object -t tree --stdin) == "$tree" ]] || fail "Local Git tree content mismatch for $id"
    mkdir -p -- "$directory"
    git -C "$repository" archive --format=tar "$tree" | tar -x --no-same-owner --no-same-permissions -C "$directory"
    verify_git_tree "$repository" "$tree" "$directory"

    jq -c '.objects[]' <<< "$row" > "$work/tool-objects"
    while IFS= read -r object_record; do
        name=$(jq -er '.path' <<< "$object_record")
        safe_path "$name" || fail "Unexpected locked Git object path: $name"
        git_oid=$(jq -er '.git_oid' <<< "$object_record")
        git_mode=$(jq -er '.git_mode | select(type == "number")' <<< "$object_record")
        [[ $(git -C "$repository" rev-parse --verify "$tree:$name") == "$git_oid" ]] || fail "Locked Git object mismatch: $id/$name"
        printf -v expected_mode '%06o' "$git_mode"
        [[ $(git -C "$repository" ls-tree --format='%(objectmode) %(objectname)' "$tree" -- "$name") == "$expected_mode $git_oid" ]] || fail "Git object mode differs from the lock: $id/$name"
        path=$directory/$name
        expected_digest=$(jq -r '.sha256 // empty' <<< "$object_record")
        if [[ -n $expected_digest ]]; then
            case "$git_mode" in
                40960) actual_digest=$(readlink -n -- "$path" | sha256sum); actual_digest=${actual_digest%% *} ;;
                33188|33261) actual_digest=$(sha256 "$path") ;;
                *) fail "Unsupported checksum type for $id/$name" ;;
            esac
            [[ $actual_digest == "$expected_digest" ]] || fail "Locked SHA-256 mismatch for $id/$name"
        fi
    done < "$work/tool-objects"
}

stage_java() {
    local asset version directory file name path fingerprint
    asset=$(jq -er '.worker_java.asset_name' "$lock")
    version=$(jq -er '.worker_java.version' "$lock")
    directory=$result/$(jq -er '.worker_java.destination' "$lock")
    fingerprint=$(jq -er '.worker_java.signing_primary_fingerprint' "$lock")
    for file in "$asset" "$asset.sig" adoptium-signing-key.asc; do
        [[ -f $java_root/$file && ! -L $java_root/$file ]] || fail "Missing regular Java input: $file"
        cp --reflink=auto -- "$java_root/$file" "$work/$file"
    done
    [[ $(stat -c %s -- "$work/$asset") == "$(jq -er '.worker_java.compressed_bytes' "$lock")" ]] || fail 'Java archive size differs from the lock'
    verify_sha256 "$work/$asset" "$(jq -er '.worker_java.sha256' "$lock")"
    verify_sha256 "$work/$asset.sig" "$(jq -er '.worker_java.detached_signature_sha256' "$lock")"
    verify_sha256 "$work/adoptium-signing-key.asc" "$(jq -er '.worker_java.signing_key_sha256' "$lock")"
    mkdir -m 700 -- "$work/gpg"
    gpg --homedir "$work/gpg" --no-options --batch --dearmor --output "$work/gpg/adoptium.gpg" -- "$work/adoptium-signing-key.asc"
    gpgv --homedir "$work/gpg" --keyring "$work/gpg/adoptium.gpg" --status-fd 1 -- "$work/$asset.sig" "$work/$asset" > "$work/gpg/status"
    awk -v fingerprint="$fingerprint" '$1=="[GNUPG:]" && $2=="VALIDSIG" {count++; if ($3==fingerprint || $12==fingerprint) valid++} END {exit !(count==1 && valid==1)}' "$work/gpg/status" || fail 'Java archive signature is from an unexpected key'

    tar -tz --quoting-style=escape -f "$work/$asset" > "$work/java-paths"
    while IFS= read -r name; do
        name=${name%/}
        [[ $name == "$version" || $name == "$version/"* ]] && safe_path "$name" || fail "Unexpected Java archive path: $name"
    done < "$work/java-paths"
    mkdir -p -- "$directory"
    tar -xz --no-same-owner --no-same-permissions --keep-old-files --strip-components=1 -f "$work/$asset" -C "$directory"
    [[ -z $(find "$directory" ! -type f ! -type d ! -type l -print -quit) ]] || fail 'Unsupported Java archive file type'
    [[ -z $(find "$directory" -perm /7000 -print -quit) ]] || fail 'Unexpected special permission in Java archive'
    find "$directory" -type l -print0 > "$work/java-links"
    while IFS= read -r -d '' path; do
        verify_link "$directory" "$path"
    done < "$work/java-links"
    for file in bin/java bin/javac; do
        [[ -x $directory/$file ]] || fail "Missing Java executable: $file"
        readelf -hW -- "$directory/$file" > "$work/java-elf"
        grep -Eq '^[[:space:]]*Machine:[[:space:]]+AArch64$' "$work/java-elf" || fail "Java executable is not native AArch64: $file"
    done
    grep -Fxq 'OS_ARCH="aarch64"' "$directory/release" || fail 'Java release metadata does not identify AArch64'
    grep -Fxq "SEMANTIC_VERSION=\"${version#jdk-}\"" "$directory/release" || fail 'Java release version differs from the lock'
}

jq -c '.supplemental_toolchains[]' "$lock" > "$work/toolchains"
while IFS= read -r row; do
    stage_git_toolchain "$row"
done < "$work/toolchains"
stage_java

(
    cd -- "$result"
    find prebuilts -type f -print0 | sort -z | xargs -0 -r sha256sum > SHA256SUMS
    find prebuilts \( -type f -o -type d \) -printf '%p\t%m\n' | sort > modes.tsv
    find prebuilts -type l -print0 | sort -z > "$work/staged-links"
    while IFS= read -r -d '' path; do
        printf '%s\t%s\n' "$path" "$(readlink -- "$path")"
    done < "$work/staged-links" > symlinks.tsv
    jq -n --slurpfile lock "$lock" --arg lock_sha256 "$(sha256 "$lock")" \
        --arg file_checksums_sha256 "$(sha256 SHA256SUMS)" --arg modes_sha256 "$(sha256 modes.tsv)" --arg symlinks_sha256 "$(sha256 symlinks.tsv)" '
        {schema_version:1, $lock_sha256, $file_checksums_sha256, $modes_sha256, $symlinks_sha256,
         supplemental_toolchains:[$lock[0].supplemental_toolchains[] | {id, git_url, commit, tree_oid, destination}],
         worker_java:($lock[0].worker_java | {version, asset_name, sha256, signing_primary_fingerprint, destination})}
    ' > init-native-host-inputs.json
)

mv -T --no-clobber -- "$result" "$output"
[[ ! -e $result ]] || fail 'The requested output path already exists'

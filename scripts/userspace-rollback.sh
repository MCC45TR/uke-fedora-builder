#!/usr/bin/env bash
# Retain an approved Fedora userspace cohort without touching a running root.
set -euo pipefail
export LC_ALL=C
umask 077

die() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
    cat >&2 <<'USAGE'
Usage:
  userspace-rollback.sh inventory APPROVED_ROOT ARCH PACKAGE [PACKAGE...]
  userspace-rollback.sh capture APPROVED_ROOT ARCH RPM_DIR BUNDLE MAX_BYTES PACKAGE [PACKAGE...]
  userspace-rollback.sh preview CURRENT_ROOT BUNDLE MANIFEST_SHA256

Use offline Fedora RPM database snapshots for APPROVED_ROOT and CURRENT_ROOT.
The preview performs a DNF test transaction on an isolated database copy.
USAGE
    exit 64
}

readonly dbpath=/usr/lib/sysimage/rpm
readonly query=$'%{name}\t%{epoch}\t%{version}\t%{release}\t%{arch}\n'
readonly rpm_query=$'%{NAME}\t%{EPOCHNUM}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n'
readonly max_packages=4096
scratch=
staging=
trap 'if [[ -n $scratch ]]; then rm -rf -- "$scratch"; fi
      if [[ -n $staging ]]; then rm -rf -- "$staging"; fi' EXIT

valid_arch() { [[ $1 == aarch64 || $1 == x86_64 ]]; }

# Load only the snapshot's RPM database and trust material. Use an empty DNF
# repo directory and disable plugins, including automatic boot integration.
clone_database() {
    local root db special
    root=$(realpath -e -- "$1")
    [[ $root != / ]] || die 'A live host root is not an offline RPM database snapshot.'
    db=$root$dbpath
    [[ $(realpath -e -- "$db") == "$db" && -f $db/rpmdb.sqlite && ! -L $db/rpmdb.sqlite ]] ||
        die 'Expected a Fedora sqlite RPM database in the snapshot.'
    special=$(find "$db" -mindepth 1 ! -type d ! -type f -print -quit)
    [[ -z $special ]] ||
        die 'Only regular RPM database files are supported.'
    scratch=$(mktemp -d)
    mkdir -p "$scratch/root/usr/lib/sysimage" "$scratch/repos"
    cp -R --reflink=auto -- "$db" "$scratch/root$dbpath"
}

dnf_local() {
    dnf5 -C --no-plugins --setopt=reposdir="$scratch/repos" \
        --installroot="$scratch/root" --releasever=rawhide --forcearch="$arch" "$@"
}

row_id() {
    local name=$1 epoch=$2 version=$3 release=$4 platform=$5
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ &&
       $epoch =~ ^[0-9]+$ &&
       $version =~ ^[A-Za-z0-9._+~^]+$ &&
       $release =~ ^[A-Za-z0-9._+~^]+$ &&
       ( $platform == "$arch" || $platform == noarch ) ]] || return 1
    case "$name" in
        gpg-pubkey|kernel|kernel-*|senemos-uke-linux-kernel-*|grub*|shim*|dracut*|systemd-boot*|uke-verified-rescue*|uke-boot*)
            return 1
            ;;
    esac
    printf '%s-%s:%s-%s.%s\n' "$name" "$epoch" "$version" "$release" "$platform"
}

package_rows() {
    local seed
    for seed; do
        [[ $seed =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || die "Invalid package name: $seed"
        dnf_local -q repoquery --installed --qf "$query" "$seed" > "$scratch/seed"
        awk -F '\t' -v name="$seed" '$1==name {found=1} END {exit !found}' "$scratch/seed" ||
            die "Package is absent from the approved snapshot: $seed"
        awk -F '\t' -v name="$seed" '$1==name' "$scratch/seed"
    done
    dnf_local -q repoquery --installed --providers-of=requires --recursive --qf "$query" "$@"
}

rpm_id() {
    local row name epoch version release platform
    row=$(rpm --root "$scratch/root" -qp --qf "$rpm_query" -- "$1") || return 1
    IFS=$'\t' read -r name epoch version release platform <<< "$row"
    row_id "$name" "$epoch" "$version" "$release" "$platform"
}

signed() {
    local report
    report=$(rpmkeys --root "$scratch/root" --checksig --verbose "$1") &&
        grep -qiE '[[:space:]]signature.*: OK$' <<< "$report"
}

build_inventory() {
    local name epoch version release platform extra identity key
    local -A seen_names=()
    package_rows "$@" > "$scratch/rows"
    sort -u "$scratch/rows" > "$scratch/sorted"
    [[ -s $scratch/sorted && $(wc -l < "$scratch/sorted") -le $max_packages ]] ||
        die 'Empty or oversized dependency closure.'
    while IFS=$'\t' read -r name epoch version release platform extra; do
        [[ -z $extra ]]
        identity=$(row_id "$name" "$epoch" "$version" "$release" "$platform") ||
            die "Package outside the userspace rollback scope: $name.$platform"
        key=$name.$platform
        [[ ! -v 'seen_names[$key]' ]] || die "Multiple installed versions of $key"
        seen_names[$key]=1
        printf '%s\n' "$identity"
    done < "$scratch/sorted" > "$scratch/wanted"
}

capture_bundle() {
    local input output max_bytes file identity size digest remaining_blocks package_count total_bytes=0
    declare -A available=()
    input=$(realpath -e -- "$1")
    output=$(realpath -m -s -- "$2")
    max_bytes=$3
    shift 3
    [[ -d $input && ! -e $output && ! -L $output && $max_bytes =~ ^[1-9][0-9]{0,14}$ ]] ||
        die 'Expected a package directory, a new bundle path, and a positive byte limit.'
    build_inventory "$@"
    find "$input" -maxdepth 1 -type f -name '*.rpm' -print0 > "$scratch/files"
    package_count=$(tr -cd '\000' < "$scratch/files" | wc -c)
    (( package_count <= max_packages )) || die 'Supplied RPM directory exceeds the file limit.'
    while IFS= read -r -d '' file; do
        identity=$(rpm_id "$file") || continue
        if grep -Fxq -- "$identity" "$scratch/wanted"; then
            [[ ! -v 'available[$identity]' ]] || die "Ambiguous RPM input for $identity"
            available[$identity]=$file
        fi
    done < "$scratch/files"
    printf 'Architecture\t%s\n' "$arch" > "$scratch/manifest"
    while IFS= read -r identity; do
        [[ -v 'available[$identity]' ]] || die "Signed payload missing: $identity"
        file=${available[$identity]}
        size=$(stat -c '%s' -- "$file")
        total_bytes=$((total_bytes + size))
        (( total_bytes <= max_bytes )) || die 'Dependency closure exceeds the supplied byte limit.'
    done < "$scratch/wanted"
    staging=$(mktemp -d -- "$(dirname "$output")/.userspace-rollback.XXXXXXXX")
    remaining_blocks=$(df -P -- "$staging" | awk 'NR==2 {print $4}')
    [[ $remaining_blocks =~ ^[0-9]+$ ]] ||
        die 'Cannot determine free space for the rollback bundle.'
    (( remaining_blocks * 1024 >= total_bytes )) || die 'Insufficient space for the selected payloads.'
    while IFS= read -r identity; do
        file=$staging/$identity.rpm
        cp --reflink=auto -- "${available[$identity]}" "$file"
        [[ $(rpm_id "$file") == "$identity" ]] && signed "$file" ||
            die "Untrusted or inconsistent RPM: $identity"
        digest=$(sha256sum < "$file")
        printf '%s\t%s\n' "${digest%% *}" "$identity" >> "$scratch/manifest"
    done < "$scratch/wanted"
    cp -- "$scratch/manifest" "$staging/manifest.tsv"
    mv -T --no-clobber -- "$staging" "$output"
    [[ ! -e $staging ]] || die 'The bundle destination became occupied.'
    staging=
    digest=$(sha256sum < "$output/manifest.tsv")
    printf '%s\n' "${digest%% *}"
}

preview_bundle() {
    local bundle expected=$2 header digest identity actual file extra
    local -a packages=()
    local -A seen=()
    bundle=$(realpath -e -- "$1")
    [[ -f $bundle/manifest.tsv && ! -L $bundle/manifest.tsv &&
       $expected =~ ^[0-9a-f]{64}$ && $(stat -c %s -- "$bundle/manifest.tsv") -le 1048576 ]] ||
        die 'Expected a bounded manifest and its saved SHA-256 digest.'
    cp -- "$bundle/manifest.tsv" "$scratch/manifest"
    digest=$(sha256sum < "$scratch/manifest")
    [[ ${digest%% *} == "$expected" ]] || die 'Bundle manifest differs from the approved digest.'
    read -r header arch extra < "$scratch/manifest"
    [[ $header == Architecture && -z $extra ]] && valid_arch "$arch" ||
        die 'Unsupported bundle architecture.'
    while IFS=$'\t' read -r digest identity extra; do
        [[ $digest =~ ^[0-9a-f]{64}$ && $identity =~ ^[A-Za-z0-9._+~^:-]+$ &&
           -z $extra && ! -v 'seen[$identity]' && ${#packages[@]} -lt $max_packages ]] ||
            die 'Invalid bundle manifest row.'
        seen[$identity]=1
        file=$bundle/$identity.rpm
        [[ -f $file && ! -L $file && $(rpm_id "$file") == "$identity" ]] ||
            die "Missing or invalid bundle payload: $identity"
        actual=$(sha256sum < "$file")
        [[ ${actual%% *} == "$digest" ]] && signed "$file" || die "Could not authenticate $identity"
        packages+=("$file")
    done < <(tail -n +2 "$scratch/manifest")
    (( ${#packages[@]} > 0 )) || die 'The bundle has no RPMs.'
    rpm --root "$scratch/root" -qa --qf "$rpm_query" | sort > "$scratch/before"
    dnf_local -y --setopt=localpkg_gpgcheck=1 --setopt=install_weak_deps=0 \
        --setopt=tsflags=test,noscripts,notriggers,noplugins install -- "${packages[@]}"
    rpm --root "$scratch/root" -qa --qf "$rpm_query" | sort > "$scratch/after"
    cmp "$scratch/before" "$scratch/after" || die 'The test transaction changed the private RPM inventory.'
}

case ${1:-} in
    inventory)
        (( $# >= 4 )) || usage
        arch=$3
        valid_arch "$arch" || usage
        clone_database "$2"
        build_inventory "${@:4}"
        cat "$scratch/wanted"
        ;;
    capture)
        (( $# >= 7 )) || usage
        arch=$3
        valid_arch "$arch" || usage
        clone_database "$2"
        capture_bundle "${@:4}"
        ;;
    preview)
        (( $# == 4 )) || usage
        clone_database "$2"
        preview_bundle "$3" "$4"
        ;;
    *) usage ;;
esac

#!/usr/bin/env bash
# Shared archive/readback policy for the real image stage and COPR guest checks.
public_root_split_fish_labels() {
    local root=$1 contexts=$2 bin=$1/usr/bin fish_context helper helper_context copy
    [[ -f $bin/fish && ! -L $bin/fish ]] || return 0
    [[ $(realpath -e -- "$bin") == "$bin" ]] || return 1
    for helper in "$bin/fish_indent" "$bin/fish_key_reader"; do
        [[ -f $helper && ! -L $helper && $helper -ef $bin/fish ]] || continue
        fish_context=$(matchpathcon -N -n -m file -f "$contexts" /usr/bin/fish) || return
        helper_context=$(matchpathcon -N -n -m file -f "$contexts" "/usr/bin/${helper##*/}") || return
        [[ $fish_context != "$helper_context" ]] || continue
        copy=$(mktemp -- "$bin/.fish-label.XXXXXX") || return
        if ! cp --reflink=auto --preserve=mode,ownership,timestamps,xattr -- "$helper" "$copy" ||
           ! mv -Tf -- "$copy" "$helper"; then
            rm -f -- "$copy"
            return 1
        fi
    done
}

public_root_archive() {
    local root=$1 output=$2 verifier=$3 tree contexts
    [[ $(id -u) == 0 && -d $root && ! -L $root && ! -e $output && ! -L $output &&
       -x $verifier && ! -L $verifier && $(realpath "$root") != / ]] || return 1
    contexts=$root/etc/selinux/targeted/contexts/files/file_contexts
    [[ -s $contexts ]] || return 1
    for tree in dev proc sys run; do
        if findmnt --mountpoint "$root/$tree" --noheadings >/dev/null; then return 1; fi
    done
    # Fedora can hard-link the fish executable and helpers. Each inode can
    # store only one context, so split aliases with different policy labels.
    public_root_split_fish_labels "$root" "$contexts" || return
    # Label the owned staging tree, including empty virtual-filesystem roots.
    # libguestfs's relabel wrapper unconditionally excludes four such paths.
    setfiles -F -m -r "$root" "$contexts" "$root" || return
    "$verifier" verify-tree "$root" "$contexts" || return
    tar --create --format=posix --numeric-owner --one-file-system --sort=name --acls --xattrs --selinux \
        --xattrs-include=security.capability --xattrs-include=security.selinux -f "$output" -C "$root" .
}
public_root_compare() {
    local root=$1 original=$2 readback=$3 scratch=$4 auditor=$5 comparison
    [[ $(id -u) == 0 && -d $root && ! -L $root && -f $original && -f $readback && -d $scratch ]] || return 1
    # SELinux labels are generated from policy; all data, owners, modes, ACLs and
    # capability bytes must match the original staging tree independently.
    comparison=$(mktemp -d "$scratch/metadata.XXXXXX") || return
    if ! tar --compare --numeric-owner --acls --xattrs --xattrs-include=security.capability \
        -f "$readback" -C "$root" > "$comparison/diff.log" 2>&1; then
        cat "$comparison/diff.log" >&2
        return 1
    fi
    tar -tf "$original" | sed -e 's|^\./||' -e 's|/$||' | LC_ALL=C sort > "$comparison/original" || return
    tar -tf "$readback" | sed -e 's|^\./||' -e 's|/$||' | LC_ALL=C sort > "$comparison/readback" || return
    if ! cmp "$comparison/original" "$comparison/readback"; then
        diff -u "$comparison/original" "$comparison/readback" >&2 || true
        return 1
    fi
    mkdir "$comparison/root" || return
    tar --extract --numeric-owner --acls --xattrs --xattrs-include=security.capability \
        -f "$readback" -C "$comparison/root" || return
    "$auditor" "$root" "$comparison/root" || return
    if [[ $# == 7 ]]; then
        # Re-audit the complete translated payload in independent readback.
        # shellcheck source=languages.sh
        # shellcheck disable=SC1091
        source "$(dirname -- "${BASH_SOURCE[0]}")/languages.sh"
        public_language_audit "$comparison/root" "$6/rpm-language-files.tsv" "$7" \
            "$6/supported-locales.txt" "$6/serialized-language-audit.json" || return
    fi
    find "$comparison" -depth -delete
}

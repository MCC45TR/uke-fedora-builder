#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Regenerate and compare the compact package sets against the image producer.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
src=${1:-"$here/../../src/public"}
source "$src/root-packages.sh"
generate() {
    echo '// SPDX-License-Identifier: MIT'
    echo '// Generated from public_root_packages by tests/online-packages.sh'
    echo 'pub(super) const PACKAGES: [&str; 3] = ['
    local desktop lane shell name
    for desktop in kde gnome plasma-mobile; do
        public_root_packages packages rawhide dev "$desktop" bash
        mapfile -t base < <(printf '%s\n' "${packages[@]}" | LC_ALL=C sort -u)
        for name in "${base[@]}";do [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._+-]+$ ]]||return 1;done
        for lane in stable dev;do
            for shell in bash fish zsh;do
                public_root_packages live rawhide "$lane" "$desktop" "$shell" 7.3.9-72-senemos
                diff -u <(printf '%s\n' "${base[@]}" "$shell"|LC_ALL=C sort -u) <(printf '%s\n' "${live[@]}" |LC_ALL=C sort -u) >&2 || return 1
            done
        done
        printf '    "%s",\n' "${base[*]}"
    done
    echo '];'
}
if [[ ${2:-} == --generate ]];then generate;else
    result=$(generate)
    diff -u "$here/online_packages.rs" <(echo "$result")
fi

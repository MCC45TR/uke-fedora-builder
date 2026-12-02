#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Allow the stock Fedora C++ runtime while excluding its GDB Python helpers.

rescue_python_path='(^|/)(python[0-9.]*|pypy[^/]*|libpython[^/]*)(/|$)|[.](py|pyc|pyo|pyz)$'

rescue_debugger_inventory() {
    local header=$1 path mode digest
    local gcc='/usr/share/gcc-[1-9][0-9]*/python'
    local autoload='/usr/share/gdb/auto-load/usr/lib64'
    local module='(__init__|printers|xmethods)'
    local cache='cpython-[0-9]+([.]opt-[0-9]+)?[.]pyc'
    local library='libstdc[+][+][.]so([.][0-9]+)+-gdb'
    local directory="^${gcc}(/libstdcxx(/v6)?(/__pycache__)?)?$"
    local source_file="^${gcc}/libstdcxx(/v6)?/${module}\.py$"
    local compiled_file="^${gcc}/libstdcxx(/v6)?/__pycache__/${module}\.${cache}$"
    local autoload_source="^${autoload}/${library}\.py$"
    local autoload_compiled="^${autoload}/__pycache__/${library}\.${cache}$"
    while IFS=$'\t' read -r path mode digest; do
        [[ $path =~ $rescue_python_path ]] || continue
        if [[ $mode == d* && $path =~ $directory ]]; then
            continue
        fi
        if [[ $mode == -rw-r--r-- && $digest =~ ^[0-9a-f]{64}$ &&
            ( $path =~ $source_file || $path =~ $compiled_file ||
              $path =~ $autoload_source || $path =~ $autoload_compiled ) ]]; then
            printf '%s\t%s\n' "$path" "$digest"
            continue
        fi
        printf 'Unrecognized Python payload in Fedora libstdc++: %s\n' "$path" >&2
        return 1
    done < "$header"
}

rescue_omit_debugger_files() {
    local root=$1 inventory=$2 path digest file actual
    [[ -d $root && $root != / && $(realpath -e -- "$root") == "$root" ]] || return 1
    while IFS=$'\t' read -r path digest; do
        [[ $path == /usr/share/* && $digest =~ ^[0-9a-f]{64}$ ]] || return 1
        file=$root$path
        if [[ ! -e $file && ! -L $file ]]; then continue; fi
        [[ -f $file && ! -L $file && ! -x $file && $(realpath -e -- "$file") == "$file" ]] || return 1
        actual=$(sha256sum < "$file") || return 1
        [[ ${actual%% *} == "$digest" ]] || return 1
        unlink -- "$file" || return 1
    done < "$inventory"
}

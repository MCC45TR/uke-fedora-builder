#!/bin/sh
# SPDX-License-Identifier: MIT
# Run from the shared storage or backup root. Emit only file and directory records.
set -eu
[ "$#" -eq 1 ]
case "$1" in
    DCIM|Download|Documents) ;;
    *) exit 1 ;;
esac
LC_ALL=C
export LC_ALL
find "$1" -exec sh -c '
    tab=$(printf "\t")
    cr=$(printf "\r")
    for path do
        case "$path" in
            *"$tab"*|*"$cr"*|*"
"*) printf "%s\n" "A filename contains an unsupported control character." >&2; exit 1 ;;
        esac
        if [ -L "$path" ]; then
            printf "%s\n" "The selected tree contains a symbolic link." >&2
            exit 1
        elif [ -d "$path" ]; then
            printf "D\t%s\n" "$path"
        elif [ -f "$path" ]; then
            size=$(stat -c %s "$path") || exit
            hash=$(sha256sum < "$path") || exit
            printf "F\t%s\t%s\t%s\n" "$size" "${hash%% *}" "$path"
        else
            printf "%s\n" "A selected entry is missing or is not a regular file." >&2
            exit 1
        fi
    done
' sh {} +
exit 0

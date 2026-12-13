#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

fetch_graphics_source() {
    local file=$1 digest=$2 encoding=$3 url=$4
    curl -qfsSL --proto '=https' --proto-redir '=https' --retry 2 \
        --max-time 45 --max-filesize 16000000 "$url" -o "$work/download"
    case $encoding in
        base64) base64 -d < "$work/download" > "$root/$file" ;;
        raw) mv -- "$work/download" "$root/$file" ;;
        gitiles-tar)
            # Gitiles stamps archives at request time.
            mkdir -m755 -- "$work/extracted"
            tar -xpzf "$work/download" --no-same-owner -C "$work/extracted"
            tar --format=gnu --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
                -C "$work/extracted" -cf - . | gzip -n > "$root/$file"
            find "$work/extracted" -depth -delete
            ;;
        *) fail "unknown source encoding $encoding" ;;
    esac
    (cd -- "$root" && printf '%s  %s\n' "$digest" "$file" | sha256sum --check --strict -)
    printf '%s  %s\n' "$digest" "$file" >> "$root/INPUTS.sha256"
}

write_graphics_source_bundle() {
    tar -C "$work" --sort=name --mtime='2026-06-17 00:07:40 UTC' --owner=0 --group=0 \
        --numeric-owner -cf - "$name" | gzip -n > "$work/$name.tar.gz"
    mv -nT -- "$work/$name.tar.gz" "$output"
    [[ ! -f $work/$name.tar.gz ]] || fail 'output appeared during source preparation'
}

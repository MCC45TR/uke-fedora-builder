#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS allocator AIDL sources: %s\n' "$*" >&2; exit 1; }

name=uke-gbos-allocator-aidl-android-17.0.0
[[ $# == 1 && ${1##*/} == "$name.tar.gz" && ! -e $1 && ! -L $1 ]] ||
    fail "usage: ${0##*/} NEW_PATH/$name.tar.gz"
output=$(realpath -m -- "$1")
work=$(mktemp -d -- "${output%/*}/.gbos-allocator-source.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
root=$work/$name
mkdir -p -- "$root/inputs/"{aidl-host,target,notices}

fetch() {
    local file=$1 digest=$2 encoding=$3 url=$4
    curl -qfsSL --proto '=https' --proto-redir '=https' --retry 2 \
        --max-time 45 --max-filesize 16000000 "$url" -o "$work/download"
    case $encoding in
        base64) base64 -d < "$work/download" > "$root/$file" ;;
        raw) mv -- "$work/download" "$root/$file" ;;
        gitiles-tar)
            # Gitiles stamps archives at request time. Hash the same tree
            # with stable compression, timestamps and ownership.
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

gitiles=https://android.googlesource.com/platform
interfaces=$gitiles/hardware/interfaces/+archive/0162af698935100a590b7359581ac8b1b80693e5
binder=$gitiles/frameworks/native/+archive/ae266dcb706d083868578cfedce381ef44488a07/libs/binder/ndk
clang_source=$gitiles/prebuilts/clang/host/linux-x86
clang_revision=29182889399818f97baa65ea238c80e8117981eb
clang_tree=$clang_source/+/$clang_revision/clang-r584948
clang_libcxx=$clang_tree/android_libc%2B%2B/platform/aarch64
sdk=$gitiles/prebuilts/sdk/+/0f07e8d60ab0aba46129e427101f96ba459a95c1/tools/linux
vndk=$gitiles/prebuilts/vndk/v34/+/c6a2527f4e03a89896f9d44331bc6fe91f679aab

fetch inputs/common2.tar.gz 1f99a06c7fe8a70b17143599f9392f1fcd0f25032a85421e40be2440023aa048 gitiles-tar \
    "$interfaces/common/aidl/aidl_api/android.hardware.common/2.tar.gz"
fetch inputs/graphics7.tar.gz e60094441c255fc174fc96ad90cc26ebef6e500a61e38d6d9e7f7bc90649590e gitiles-tar \
    "$interfaces/graphics/common/aidl/aidl_api/android.hardware.graphics.common/7.tar.gz"
fetch inputs/allocator3.tar.gz cc31fa5154af799c19cf4bb78dd7aa212621d5cfb5b4af0cf22b558c2e387494 gitiles-tar \
    "$interfaces/graphics/allocator/aidl/aidl_api/android.hardware.graphics.allocator/3.tar.gz"
fetch inputs/binder-cpp.tar.gz 13e8b86e2da1e4b765d5635ea7b0bce4ba5250fd0dad5cf3d859041589892ca3 gitiles-tar \
    "$binder/include_cpp.tar.gz"
fetch inputs/binder-ndk.tar.gz c08367392ad5e83865e6595857d802060a691e21b05bb96f7f46eeddd8da5cba gitiles-tar \
    "$binder/include_ndk.tar.gz"
fetch inputs/binder-platform.tar.gz b5e5db97240f5b87405b697b67ef3640b47783943d57c3c1a0527e0982607e69 gitiles-tar \
    "$binder/include_platform.tar.gz"
fetch inputs/clang-libcxx-headers.tar.gz cda22b107b1258c5284cbdd54d8f14002373b4575c56064e0504fbb54a66c686 gitiles-tar \
    "$clang_source/+archive/$clang_revision/clang-r584948/include/c++/v1.tar.gz"
fetch inputs/platform-config-site 6a0ae8a59c944241e5dce284bb0f42f91f4cff48cb07f1b752a35e2fec9cfc08 base64 \
    "$clang_libcxx/include/c%2B%2B/v1/__config_site?format=TEXT"
fetch inputs/target/libc++.so 005fc88c8a3fe66f652cfff60145025fede03383b665f5d138c982d346cff672 base64 \
    "$clang_libcxx/lib/libc%2B%2B.so?format=TEXT"
fetch inputs/target/libbinder_ndk.so bde3975d0eac6462ac7a6a4fa620eb3f43ff5779b9b5bfd2762269031dcca89a base64 \
    "$vndk/arm64/arch-arm64-armv8-a/shared/llndk-stub/libbinder_ndk.so?format=TEXT"
fetch inputs/aidl-host/aidl a8e94efb8959dae0c75c736ffacd5aa2c6296c9b2173720e67756500e6065ce4 base64 \
    "$sdk/bin/aidl?format=TEXT"
fetch inputs/aidl-host/libc++.so 6aa74cf44753582e5f87a0b6c70743ca1f220f750b10b89b5016339661ce3bf2 base64 \
    "$sdk/lib64/libc%2B%2B.so?format=TEXT"
fetch LICENSE cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30 raw \
    https://www.apache.org/licenses/LICENSE-2.0.txt
fetch inputs/notices/LLVM-NOTICE.txt f96f763beb66a7ba7a667647fc64c0226ace875e590c831fdd9579ec1c1d91e1 base64 \
    "$clang_tree/NOTICE?format=TEXT"

chmod 755 -- "$root/inputs/aidl-host/aidl"
tar -C "$work" --sort=name --mtime='2026-06-17 00:07:40 UTC' --owner=0 --group=0 \
    --numeric-owner -cf - "$name" | gzip -n > "$work/$name.tar.gz"
mv -nT -- "$work/$name.tar.gz" "$output"
[[ ! -f $work/$name.tar.gz ]] || fail 'output appeared during source preparation'

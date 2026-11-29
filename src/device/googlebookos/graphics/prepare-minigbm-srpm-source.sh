#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS minigbm sources: %s\n' "$*" >&2; exit 1; }

name=uke-gbos-minigbm-android-17.0.0
[[ $# == 1 && ${1##*/} == "$name.tar.gz" && ! -e $1 && ! -L $1 ]] ||
    fail "usage: ${0##*/} NEW_PATH/$name.tar.gz"
output=$(realpath -m -- "$1")
work=$(mktemp -d -- "${output%/*}/.gbos-minigbm-source.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
root=$work/$name
mkdir -p -- "$root/inputs/"{headers,target}
source "$(dirname -- "$(realpath -e -- "$0")")/graphics-source-bundle.sh"

gitiles=https://android.googlesource.com/platform
framework=$gitiles/frameworks/native/+archive/ae266dcb706d083868578cfedce381ef44488a07/libs
core=$gitiles/system/core/+archive/545d2487e38192a2ce25040897ced877cf6b4f53
vndk=$gitiles/prebuilts/vndk/v34/+/c6a2527f4e03a89896f9d44331bc6fe91f679aab/arm64/arch-arm64-armv8-a/shared

fetch_graphics_source inputs/minigbm.tar.gz 5e10e07de1047721ff04ac9d818298b4af36937ab12a228fd64652ff14ef2801 gitiles-tar \
    "$gitiles/external/minigbm/+archive/ce79bbee67b3e2ea7abb110e1415e9ceceaa6471.tar.gz"
fetch_graphics_source inputs/headers/libdrm.tar.gz 8ef869bea9cd05b4974ff8c30ad51d6362ff664caf84c6fd109c2b93f6f4023a gitiles-tar \
    "$gitiles/external/libdrm/+archive/12b44e2c3b5186a7e84a5f21830b077cb8587861.tar.gz"
fetch_graphics_source inputs/headers/libhardware.tar.gz e28689f5b9b12e6e2498f98b47b63964f4f95c8a534da4f2bd504d16b972ff7a gitiles-tar \
    "$gitiles/hardware/libhardware/+archive/97ee3e33ec5ba48c0eca8341ed377ac4497a0678/include_all.tar.gz"
fetch_graphics_source inputs/headers/liblog.tar.gz ddfa8f1bb5ee650bdcd046c43a233a041ced9a2e2ba195bbbdc94142eb3e85b4 gitiles-tar \
    "$gitiles/system/logging/+archive/d35ba620451b28512f46ebb5421f783fd77968d5/liblog/include.tar.gz"
fetch_graphics_source inputs/headers/libbase.tar.gz dc4db848fbaa047ec01ffa4ce13f1141435c616c9d39ad28c77d9a544341ae74 gitiles-tar \
    "$gitiles/system/libbase/+archive/fef4173e19d97cd4b4fc09a06bccbf800d0d3937/include.tar.gz"
fetch_graphics_source inputs/headers/libdmabufheap.tar.gz 9ba25811bf2cfa94d498b46146c07099cf53e95a4e52fef1b22ed694a73c08a5 gitiles-tar \
    "$gitiles/system/memory/libdmabufheap/+archive/09fe72b6ce0feead1b97c2859979b125f815d9b0/include.tar.gz"
fetch_graphics_source inputs/BufferAllocator.cpp 942c17832ea9c10851de7d163675cdddf801aa179860c9cf6e4f90790b27cbfb base64 \
    "$gitiles/system/memory/libdmabufheap/+/09fe72b6ce0feead1b97c2859979b125f815d9b0/BufferAllocator.cpp?format=TEXT"
fetch_graphics_source inputs/headers/libcutils.tar.gz 09387b9edd8fb77135da2f59e7c4816de996c0f3bcd145379a529cf7c955c331 gitiles-tar \
    "$core/libcutils/include.tar.gz"
fetch_graphics_source inputs/headers/libsystem.tar.gz 76c18f05fc5ed3d6005a9a54ec88e4dd2c81f5a28b1dc0f484ba0615d678df66 gitiles-tar \
    "$core/libsystem/include.tar.gz"
fetch_graphics_source inputs/headers/libsync.tar.gz 9578442f166a68bff429f115207ff7f193b0b10cf348712e82e4a2dcf4ff3d76 gitiles-tar \
    "$core/libsync/include.tar.gz"
fetch_graphics_source inputs/headers/nativewindow.tar.gz 5dee105584bcc3c80ef6a3b8bcb823e0284ddbb6d3d6bbe2debf769f2ac9fb7e gitiles-tar \
    "$framework/nativewindow/include.tar.gz"
fetch_graphics_source inputs/headers/nativebase.tar.gz 62a79745da181301513a215096eadb7049edcd84bdf3b7f63ce47cdce97891a0 gitiles-tar \
    "$framework/nativebase/include.tar.gz"
fetch_graphics_source inputs/target/libcutils.so f976440c5b82c7b30194b70b53d2c75a6bf37183929ead1b6bb4512d89b7fe8c base64 \
    "$vndk/vndk-sp/libcutils.so?format=TEXT"
fetch_graphics_source inputs/target/libbase.so 1726ee324728b50e7a672681dc08c82aa6a1608dd282eddcc0595ab3a68a8e40 base64 \
    "$vndk/vndk-sp/libbase.so?format=TEXT"
fetch_graphics_source inputs/target/libgralloctypes.so 6d4abaaf1bfdec0ff4b2c2d4382d7584b9de21c9b84fdad84774e131aa6520f7 base64 \
    "$vndk/vndk-sp/libgralloctypes.so?format=TEXT"
fetch_graphics_source inputs/target/libnativewindow.so 424fc043740aa9113649b89893b28f0a99bb3673ec1a421e3f990af6207e0e5d base64 \
    "$vndk/llndk-stub/libnativewindow.so?format=TEXT"
fetch_graphics_source inputs/target/liblog.so 378510516701aa5438836da459e0e78128f300e797e57a4642a3830116af35c6 base64 \
    "$vndk/llndk-stub/liblog.so?format=TEXT"
fetch_graphics_source inputs/target/libsync.so c0f70ddb83a9bafb7f014cdeeba04247f53b427ca00fc606b744b7da61638218 base64 \
    "$vndk/llndk-stub/libsync.so?format=TEXT"

write_graphics_source_bundle

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'Uke GooglebookOS minigbm HAL sources: %s\n' "$*" >&2; exit 1; }

name=uke-gbos-minigbm-hal-android-17.0.0
[[ $# == 1 && ${1##*/} == "$name.tar.gz" && ! -e $1 && ! -L $1 ]] ||
    fail "usage: ${0##*/} NEW_PATH/$name.tar.gz"
output=$(realpath -m -- "$1")
work=$(mktemp -d -- "${output%/*}/.gbos-minigbm-hal-source.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
root=$work/$name
mkdir -p -- "$root/inputs/"{headers,target}
source "$(dirname -- "$(realpath -e -- "$0")")/graphics-source-bundle.sh"

gitiles=https://android.googlesource.com/platform
interfaces=$gitiles/hardware/interfaces/+archive/0162af698935100a590b7359581ac8b1b80693e5
framework=$gitiles/frameworks/native/+archive/ae266dcb706d083868578cfedce381ef44488a07
vndk_repo=$gitiles/prebuilts/vndk/v34
vndk_revision=c6a2527f4e03a89896f9d44331bc6fe91f679aab
vndk_include=$vndk_repo/+archive/$vndk_revision/arm64/include
vndk_sp=$vndk_repo/+/$vndk_revision/arm64/arch-arm64-armv8-a/shared/vndk-sp

fetch_graphics_source inputs/allocator2.tar.gz 7b3ccdc9150289ff9573cd80ce9b4cad9831d83f224b73d0e75d6a4c58b6cc0a gitiles-tar \
    "$interfaces/graphics/allocator/aidl/aidl_api/android.hardware.graphics.allocator/2.tar.gz"
fetch_graphics_source inputs/headers/aidl-support.tar.gz ba6668f80654629cf1d9995947cb55d2cc5322d1961e902cd4732c7212e371e6 gitiles-tar \
    "$interfaces/common/support.tar.gz"
fetch_graphics_source inputs/headers/mapper-stablec.tar.gz bd782798089f9d3284bd933159fc21cf03f5bed7bc094665205b9601111c02e7 gitiles-tar \
    "$interfaces/graphics/mapper/stable-c/include.tar.gz"
fetch_graphics_source inputs/headers/mapper-utils.tar.gz 7f2f38b0a3362739c4471a50c2feea4082bbbabb4a0dc6ff5baf957692bc3468 gitiles-tar \
    "$interfaces/graphics/mapper/stable-c/implutils.tar.gz"
fetch_graphics_source inputs/headers/gralloctypes.tar.gz d112bac33ca90277fb5d3d15c44b29b14cb0f2416bf6a78fcde806bb5eb1bb67 gitiles-tar \
    "$framework/libs/gralloc/types/include.tar.gz"
fetch_graphics_source inputs/headers/vndk-graphics.tar.gz 1c5a31ff08e353c1152a6d8a825ca1396416efcc6460015558ca66e832fc6b63 gitiles-tar \
    "$vndk_include/generated-headers/hardware/interfaces/graphics.tar.gz"
fetch_graphics_source inputs/headers/vndk-hidl-generated.tar.gz 7ed9dd155113a3eaa09e1743026c507ab8d751bdce84e50c1914203ee14533fc gitiles-tar \
    "$vndk_include/generated-headers/system/libhidl/transport.tar.gz"
fetch_graphics_source inputs/headers/vndk-hidl.tar.gz bf6838bd8ff9fa2d3c2768588f3e842b278a5086db72ef508c5cf6d0ece18116 gitiles-tar \
    "$vndk_include/system/libhidl.tar.gz"
fetch_graphics_source inputs/headers/vndk-libutils.tar.gz 80e63eda1c8c07e7c0bd5d89ca69fef8c7f4a1a4cf7dfe51eb7c17c2e33a083a gitiles-tar \
    "$vndk_include/system/core/libutils/include.tar.gz"
fetch_graphics_source inputs/headers/libfmq.tar.gz b2eb8fb9236ae15ae6278ade7f9d303339644b6c0d038800f5438f2e9fc4a2ee gitiles-tar \
    "$vndk_include/system/libfmq/include.tar.gz"
fetch_graphics_source inputs/headers/libfmq-base.tar.gz ab6d0fb97fe7748583f9a67a6205442fef0aad71d99d26aff3b97aa191321b8f gitiles-tar \
    "$vndk_include/system/libfmq/base.tar.gz"
fetch_graphics_source inputs/headers/libhwbinder.tar.gz 56adbcb54aa8769580ab2894748bc23ce46321af3f7d210e1903c871bbba877b gitiles-tar \
    "$vndk_include/system/libhwbinder/include.tar.gz"
fetch_graphics_source inputs/target/android.hardware.graphics.mapper@4.0.so e66da5863358415b1a8c5cdffc1e2ed6e98a32f4860fd033ea944369952d154c base64 \
    "$vndk_sp/android.hardware.graphics.mapper@4.0.so?format=TEXT"
fetch_graphics_source inputs/target/libhidlbase.so 121d93d90c71223c868ee2a7e5bafedece2300b3b8b1f16eef9777ea9fe6dc66 base64 \
    "$vndk_sp/libhidlbase.so?format=TEXT"
fetch_graphics_source inputs/target/libutils.so 97b25aba19e069dac1b3840db47a142e274b6b69d7d4c75f21c52ac75c2b3ac6 base64 \
    "$vndk_sp/libutils.so?format=TEXT"

write_graphics_source_bundle

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Soong and Make use these class libraries for host modules targeting Java 8.
# The native JVM and compiler stay on OVERRIDE_ANDROID_JAVA_HOME.
set -Eeuo pipefail
export LC_ALL=C
umask 077
[[ $# == 1 && -d $1 && ! -L $1 ]] || exit 64
base=$(realpath -e -- "$1")
target=$base/linux-arm64
[[ ! -e $target && ! -L $target ]]
work=$(mktemp -d -- "$base/.uke-classpath.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir "$work/result"

# platform/prebuilts/jdk/jdk8 at 6cd518be7a7147ed5b1053edfbf66379bf5a45f9.
# Copy only the three JARs read by java/base.go and core/java_common.mk.
stage() {
    local name=$1 hash=$2 entry=$3 input=$base/linux-x86/$1 output=$work/result/$1
    [[ -f $input && $(realpath -e -- "$input") == "$input" ]]
    mkdir -p -- "${output%/*}"
    cp --reflink=auto -- "$input" "$output"
    printf '%s  %s\n' "$hash" "$output" | sha256sum --check --strict --quiet
    unzip -tqq "$output" "$entry"
    chmod 0644 "$output"
}
stage jre/lib/jce.jar e827c8c87173ffcac2b0c795449d716d537f9c5b08739e87b0e13074b72defa6 javax/crypto/Cipher.class
stage jre/lib/rt.jar 64b417cee57a5b4da1be6dc5f59bb969ccc250a0124690e0d71140e9036008c7 java/lang/Object.class
stage lib/tools.jar 8d59e27ea29bf5c9e6d12e4a53e322a9686bc376fc8f98780366ae9091481688 com/sun/tools/javac/api/JavacTool.class
mv -T --no-clobber -- "$work/result" "$target"
[[ ! -e $work/result ]]
echo 'Verified and staged OpenJDK 8 class libraries for the native ARM64 Android build'

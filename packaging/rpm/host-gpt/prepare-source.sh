#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C
umask 077
if [[ $# != 7 || ! $2 =~ ^[a-f0-9]{40}$ || ! -f $3 || -L $3 || ! -f $5 || -L $5 || ! -f $6 || -L $6 || -e $7 || -L $7 ]]; then
    printf '%s\n' 'Usage: prepare-source.sh RECOVERY_REPO RECOVERY_COMMIT PC_GPT_PATCH_OR_EMPTY_FILE JSONCPP_REPO OPENSSL_ARCHIVE X86_64_SDK_ARCHIVE NEW_RPM_TOPDIR' >&2
    exit 2
fi
recovery=$(realpath -e -- "$1")
recovery_commit=$2
overlay=$(realpath -e -- "$3")
jsoncpp=$(realpath -e -- "$4")
ssl=$(realpath -e -- "$5")
sdk=$(realpath -e -- "$6")
output=$(realpath -m -- "$7")
ssl_pin=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
sdk_pin=05ab52aa7be10f0d66d9d86d4c14ab3f7568d1d2bd75eb140a946ce70870e65c
[[ $(sha256sum < "$ssl" | cut -d ' ' -f 1) == "$ssl_pin" ]]
[[ $(sha256sum < "$sdk" | cut -d ' ' -f 1) == "$sdk_pin" ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
builder=$(git -C "$here" rev-parse --show-toplevel)
builder_commit=$(git -C "$builder" rev-parse HEAD)
jsoncpp_commit=8f65e4b14b9946910e1519231097870b5953b00f
family=uke-host-gpt
folder=$family-1.0.0
component=src/device/xiaomi/uke/recoveryctl
work=$(mktemp -d -- "${output}.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
source=$work/$folder
mkdir -p "$source/jsoncpp" "$work/rpm/"{SOURCES,SPECS,SRPMS}
git -C "$recovery" archive "$recovery_commit" LICENSE "$component" \
    src/device/xiaomi/uke/{ure-device-identity.hpp,ure-telemetry.hpp,clock-sync/clock-mount-policy.hpp} |
    tar -xf - -C "$source"
if [[ -s $overlay ]]; then
    git -C "$source" apply --check --whitespace=error-all "$overlay"
    git -C "$source" apply --whitespace=error-all "$overlay"
fi
build_fix=$here/rescue-error-write.patch
git -C "$source" apply --check --whitespace=error-all "$build_fix"
git -C "$source" apply --whitespace=error-all "$build_fix"
git -C "$jsoncpp" archive "$jsoncpp_commit" LICENSE include src/lib_json | tar -xf - -C "$source/jsoncpp"
git -C "$builder" archive "$builder_commit" tests/fastboot-installer-request.sh \
    configs/images/rawhide-fastboot/install.sh \
    src/image/{plan-host-gpt,prepare-fastboot-gpt,import-gpt-capture,prepare-shared-payloads,make-boot-state-image}.sh |
    tar -xf - -C "$source"
install -m0755 -- "$here/build-x86-client.sh" "$source/build-x86-client.sh"
jq -n --arg recovery "$recovery_commit" --arg jsoncpp "$jsoncpp_commit" --arg builder "$builder_commit" --arg ssl "$ssl_pin" --arg sdk "$sdk_pin" \
    --arg overlay "$(sha256sum < "$overlay" | cut -d ' ' -f 1)" --arg fix "$(sha256sum < "$build_fix" | cut -d ' ' -f 1)" '
    {schema_version:1, recoveryctl_source:$recovery, recoveryctl_overlay_sha256:$overlay,
     pc_build_fix_sha256:$fix,
     jsoncpp_source:$jsoncpp, openssl_source_sha256:$ssl, x86_64_sdk_sha256:$sdk, installer_source:$builder}
' > "$source/source-identity.json"
epoch=$(git -C "$builder" show -s --format=%ct "$builder_commit")
tar --sort=name --format=gnu --mtime="@$epoch" --numeric-owner --owner=0 --group=0 \
    -cJf "$work/rpm/SOURCES/$folder.tar.xz" -C "$work" "$folder"
install -m644 -- "$ssl" "$work/rpm/SOURCES/openssl-3.5.10.tar.gz"
install -m644 -- "$sdk" "$work/rpm/SOURCES/fedora-rawhide-x86_64-static-sdk.tar.xz"
install -m644 -- "$here/$family.spec" "$work/rpm/SPECS/$family.spec"
mv -T --no-clobber -- "$work/rpm" "$output"
[[ ! -e $work/rpm ]]
printf '%s\n' "$output/SPECS/$family.spec"

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
export LC_ALL=C
umask 077

[[ $# == 3 && -f $1/meson.build && -f $2/source.properties && ! -e $3 && ! -L $3 ]] || {
    printf 'Usage: %s MESA_SOURCE ANDROID_NDK NEW_OUTPUT_DIR\n' "${0##*/}" >&2
    exit 64
}
source_tree=$(realpath -e -- "$1")
ndk=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
tools=$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin
paths=$tools${output%/*}
[[ $paths != *"'"* && $paths != *$'\n'* && $paths != *'\'* ]]
for tool in aarch64-linux-android34-clang aarch64-linux-android34-clang++ llvm-ar llvm-strip; do
    [[ -x $tools/$tool ]]
done
work=$(mktemp -d -- "${output%/*}/.gbos-turnip.XXXXXXXX")
cleanup() {
    local status=$?
    if ((status)) && [[ -s $work/build/meson-logs/meson-log.txt ]]; then
        tail -80 "$work/build/meson-logs/meson-log.txt" >&2
    fi
    find "$work" -depth -delete
}
trap cleanup EXIT
mkdir "$work/result"

cat > "$work/aarch64-android.cross" <<EOF
[binaries]
c = '$tools/aarch64-linux-android34-clang'
cpp = '$tools/aarch64-linux-android34-clang++'
ar = '$tools/llvm-ar'
strip = '$tools/llvm-strip'
pkg-config = '/usr/bin/pkg-config'

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'

[properties]
needs_exe_wrapper = true
pkg_config_libdir = ['$work/empty-pkgconfig']

[built-in options]
c_link_args = ['-static-libstdc++']
cpp_link_args = ['-static-libstdc++']
EOF
mkdir "$work/empty-pkgconfig"
env -u CFLAGS -u CXXFLAGS -u CPPFLAGS -u LDFLAGS PKG_CONFIG_PATH= \
    meson setup "$work/build" "$source_tree" --cross-file "$work/aarch64-android.cross" \
    --prefix=/usr --libdir=lib64 --buildtype=release --wrap-mode=nodownload --force-fallback-for=libdrm,zlib \
    -Dplatforms=android -Dplatform-sdk-version=34 -Dandroid-stub=true \
    -Dandroid-libbacktrace=disabled -Dandroid-libperfetto=disabled \
    -Dvulkan-drivers=freedreno -Dfreedreno-kmds=msm \
    -Dgallium-drivers= -Dopengl=false -Dgles1=disabled -Dgles2=disabled \
    -Degl=disabled -Dglx=disabled -Dgbm=disabled -Dllvm=disabled \
    -Dexpat=disabled -Dzlib=enabled -Dzstd=disabled -Dshader-cache=enabled \
    -Dallow-fallback-for=libdrm -Dlibdrm:default_library=static -Dzlib:default_library=static
ninja -C "$work/build" "-j${TURNIP_BUILD_JOBS:-4}"
meson install -C "$work/build" --no-rebuild --destdir "$work/install"

driver=$work/result/libvulkan_freedreno.so
"$tools/llvm-strip" --strip-unneeded -o "$driver" "$work/install/usr/lib64/libvulkan_freedreno.so"
readelf -h "$driver" > "$work/header"
readelf -n "$driver" > "$work/notes"
readelf --wide -d "$driver" > "$work/dynamic"
readelf --wide --dyn-syms "$driver" > "$work/symbols"
grep -Eq '^  Machine: +AArch64$' "$work/header"
grep -Eq '^  Android[[:space:]]' "$work/notes"
grep -Eq ' OBJECT +GLOBAL +DEFAULT +[0-9]+ HMI$' "$work/symbols"
if grep -Eq 'GLIBC_|\(RPATH\)|\(RUNPATH\)|\[(libz|libdrm[^]]*|libc\+\+(_shared)?|libgsl)\.so\]' "$work/dynamic" "$work/symbols"; then
    printf 'Turnip has an unexpected runtime dependency or library search path.\n' >&2
    exit 1
fi
awk -F'[][]' '/\(NEEDED\)/ {print $2}' "$work/dynamic" > "$work/result/NEEDED.txt"
(cd "$work/result"; sha256sum libvulkan_freedreno.so > SHA256SUMS)
mv -nT -- "$work/result" "$output"
[[ ! -d $work/result ]]

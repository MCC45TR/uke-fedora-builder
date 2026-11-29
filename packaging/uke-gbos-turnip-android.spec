Name:           uke-gbos-turnip-android
Version:        26.3.1
Release:        2%{?dist}
Summary:        Mesa Turnip Vulkan HAL for Android AArch64 with MSM DRM
License:        MIT AND Zlib AND BSD-3-Clause AND Apache-2.0 WITH LLVM-exception
URL:            https://mesa3d.org/
Source0:        https://archive.mesa3d.org/mesa-%{version}.tar.xz
Source1:        build-turnip-android.sh
Source2:        https://dri.freedesktop.org/libdrm/libdrm-2.4.133.tar.xz
Source3:        https://zlib.net/fossils/zlib-1.3.1.tar.gz
Source4:        https://wrapdb.mesonbuild.com/v2/zlib_1.3.1-1/get_patch#/zlib_1.3.1-1_patch.zip
ExclusiveArch:  x86_64
AutoReqProv:    no
BuildRequires:  bash
BuildRequires:  binutils
BuildRequires:  bison
BuildRequires:  curl
BuildRequires:  flex
BuildRequires:  gcc-c++
BuildRequires:  glslang
BuildRequires:  meson
BuildRequires:  ninja-build
BuildRequires:  pkgconf-pkg-config
BuildRequires:  python3-mako
BuildRequires:  python3-pyyaml
BuildRequires:  python3-packaging
BuildRequires:  unzip

%global debug_package %{nil}
%global __os_install_post %{nil}

%description
Carries the Android Vulkan HAL and a dependency inventory as image build
inputs for Uke GooglebookOS. The payload uses Android's Bionic runtime
and the native Linux MSM DRM interface.

%prep
printf '%%s  %%s\n' 4e4e438eac7b840a9383988cbb7c08dad8041da544b9319fc26d319fa7348961 %{SOURCE0} | sha256sum --check --strict -
%autosetup -n mesa-%{version}
mkdir -p subprojects/packagecache
install -m644 %{SOURCE2} %{SOURCE3} %{SOURCE4} subprojects/packagecache/
(cd subprojects/packagecache; printf '%%s\n' \
    'fc68f9d0ba2ea63c9432a299e14fea09fad7a8a66e8039fcd7802ca59f77b4f5  libdrm-2.4.133.tar.xz' \
    '9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23  zlib-1.3.1.tar.gz' \
    'e79b98eb24a75392009cec6f99ca5cdca9881ff20bfa174e8b8926d5c7a47095  zlib_1.3.1-1_patch.zip' | sha256sum --check --strict -)

%build
ndk_archive=android-ndk-r30-linux.zip
available=$(df -B1 --output=avail . | tail -n 1)
test "$available" -gt 8589934592
curl -qfsSL --proto '=https' --retry 1 --max-time 140 --max-filesize 738633529 \
    https://dl.google.com/android/repository/android-ndk-r30-linux.zip -o "$ndk_archive"
test "$(stat -c %%s "$ndk_archive")" = 738633529
printf '%%s  %%s\n' 753611f410d002cfcd3f3dc2ef49aad532089d3180b436c060a90bf0fcb64df2 "$ndk_archive" | sha256sum --check --strict -
unzip -q "$ndk_archive" 'android-ndk-r30/NOTICE' 'android-ndk-r30/source.properties' \
    'android-ndk-r30/toolchains/llvm/prebuilt/linux-x86_64/*'
TURNIP_BUILD_JOBS=%{?_smp_build_ncpus}%{!?_smp_build_ncpus:4} \
    bash %{SOURCE1} "$PWD" "$PWD/android-ndk-r30" output
sed -n '/^ \* Copyright 1999 Precision Insight/,/^ \*\//p' \
    subprojects/libdrm-2.4.133/xf86drm.c > LIBDRM-LICENSE
test -s LIBDRM-LICENSE

%install
install -d %{buildroot}%{_datadir}/%{name}
install -m644 output/libvulkan_freedreno.so output/SHA256SUMS output/NEEDED.txt \
    %{buildroot}%{_datadir}/%{name}/

%check
(cd output; sha256sum --check --strict SHA256SUMS)

%files
%license docs/license.rst LIBDRM-LICENSE subprojects/zlib-1.3.1/LICENSE android-ndk-r30/NOTICE
%{_datadir}/%{name}

%changelog
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 26.3.1-2
- Isolate the Android target flags from the Fedora host RPM flags.
- Stage the Meson-installed HAL for linker namespace validation.

* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 26.3.1-1
- Add the Android AArch64 MSM DRM Vulkan artifact build.

Name:           uke-gbos-minigbm-android
Version:        17.0.0
Release:        2%{?dist}
Summary:        AArch64 Android MSM minigbm and legacy gralloc HAL
License:        BSD-3-Clause AND MIT AND Apache-2.0 WITH LLVM-exception
URL:            https://android.googlesource.com/platform/external/minigbm/
Source0:        %{name}-%{version}.tar.gz
Source1:        build-minigbm-android.sh
Source2:        uke-gbos-allocator-aidl-android-17.0.0.tar.gz
ExclusiveArch:  x86_64
AutoReqProv:    no
BuildRequires:  bash
BuildRequires:  binutils
BuildRequires:  clang
BuildRequires:  curl
BuildRequires:  lld
BuildRequires:  unzip

%global debug_package %{nil}
%global __os_install_post %{nil}

%description
Carries the Android vendor MSM minigbm buffer library and legacy gralloc
module. The target graphics clients use Bionic, MSM DRM and the platform
DMA-BUF and synchronization libraries.

%prep
%autosetup
sha256sum --check --strict INPUTS.sha256
printf '%%s  %%s\n' 98d711fd2f00246f3b306c2a50bfc22298ded55aeaa6551c5f503ca220202f13 %{SOURCE2} | sha256sum --check --strict -
mkdir android-platform
tar -xzf %{SOURCE2} --strip-components=1 -C android-platform
(cd android-platform && sha256sum --check --strict INPUTS.sha256)

%build
ndk_archive=android-ndk-r30-linux.zip
test "$(df -B1 --output=avail . | tail -n1)" -gt 2147483648
curl -qfsSL --proto '=https' --retry 1 --max-time 140 --max-filesize 738633529 \
    https://dl.google.com/android/repository/android-ndk-r30-linux.zip -o "$ndk_archive"
test "$(stat -c %%s "$ndk_archive")" = 738633529
printf '%%s  %%s\n' 753611f410d002cfcd3f3dc2ef49aad532089d3180b436c060a90bf0fcb64df2 "$ndk_archive" | sha256sum --check --strict -
toolchain=android-ndk-r30/toolchains/llvm/prebuilt/linux-x86_64
unzip -q "$ndk_archive" "$toolchain/sysroot/usr/include/*" \
    "$toolchain/sysroot/usr/lib/aarch64-linux-android/37/*" \
    "$toolchain/lib/clang/21/lib/linux/libclang_rt.builtins-aarch64-android.a"
bash %{SOURCE1} inputs android-platform/inputs android-ndk-r30 output

%install
install -d "%{buildroot}%{_datadir}/%{name}/lib64/hw"
install -m644 output/lib64/libminigbm_gralloc.so "%{buildroot}%{_datadir}/%{name}/lib64/"
install -m644 output/lib64/hw/gralloc.minigbm.so "%{buildroot}%{_datadir}/%{name}/lib64/hw/"
install -m644 output/SHA256SUMS output/*.needed "%{buildroot}%{_datadir}/%{name}/"

%check
(cd output && sha256sum --check --strict SHA256SUMS)

%files
%license output/MINIGBM-LICENSE android-platform/LICENSE android-platform/inputs/notices/LLVM-NOTICE.txt
%{_datadir}/%{name}

%changelog
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 17.0.0-2
- Link to the Android 17 DMA-BUF heap C++ ABI.

* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 17.0.0-1
- Build the MSM minigbm library and Android legacy gralloc HAL.

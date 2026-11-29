Name:           uke-gbos-minigbm-hal-android
Version:        17.0.0
Release:        2%{?dist}
Summary:        Android AArch64 MSM minigbm allocator and Mapper 5
License:        Apache-2.0 AND BSD-3-Clause AND MIT AND Apache-2.0 WITH LLVM-exception
URL:            https://android.googlesource.com/platform/external/minigbm/
Source0:        %{name}-%{version}.tar.gz
Source1:        build-minigbm-hal-android.sh
Source2:        uke-gbos-minigbm-android-17.0.0.tar.gz
Source3:        uke-gbos-allocator-aidl-android-17.0.0.tar.gz
Source4:        uke-gbos-minigbm-android-17.0.0-2.fc46.x86_64.rpm
Source5:        uke-gbos-allocator-aidl-android-17.0.0-2.fc46.x86_64.rpm
ExclusiveArch:  x86_64
AutoReqProv:    no
BuildRequires:  bash
BuildRequires:  binutils
BuildRequires:  clang
BuildRequires:  cpio
BuildRequires:  curl
BuildRequires:  lld
BuildRequires:  rpm
BuildRequires:  unzip

%global debug_package %{nil}
%global __os_install_post %{nil}

%description
Carries the Android vendor MSM allocator service, stable Mapper 5 and
the allocator's Gralloc4 utility library for the GooglebookOS image.
The three modules link to the pinned minigbm core and the fitted
Android graphics and Binder libraries.

%prep
%autosetup
sha256sum --check --strict INPUTS.sha256
printf '%%s  %%s\n' \
    90060130aa791493529cd6116d66d9295257f46d3451c5054adfc117f8ecc782 %{SOURCE2} \
    98d711fd2f00246f3b306c2a50bfc22298ded55aeaa6551c5f503ca220202f13 %{SOURCE3} \
    934346b0c5f25a82a842764796ccd4a67229ae486708e6f8e08dc13b0ff273ea %{SOURCE4} \
    d1db326e2722d8552374f8eac193e6c8d81a8a088956dfbd730cc726242082c8 %{SOURCE5} | sha256sum --check --strict -
mkdir minigbm-source android-platform link-libraries
tar -xzf %{SOURCE2} --strip-components=1 -C minigbm-source
tar -xzf %{SOURCE3} --strip-components=1 -C android-platform
(cd minigbm-source && sha256sum --check --strict INPUTS.sha256)
(cd android-platform && sha256sum --check --strict INPUTS.sha256)
(cd link-libraries && rpm2cpio %{SOURCE4} | cpio -id --quiet --no-absolute-filenames)
(cd link-libraries && rpm2cpio %{SOURCE5} | cpio -id --quiet --no-absolute-filenames)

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
bash %{SOURCE1} inputs minigbm-source/inputs android-platform/inputs link-libraries android-ndk-r30 output

%install
target="%{buildroot}%{_datadir}/%{name}"
install -d "$target/bin/hw" "$target/lib64/hw"
install -m755 output/bin/hw/android.hardware.graphics.allocator-service.minigbm "$target/bin/hw/"
install -m644 output/lib64/libminigbm_gralloc4_utils.so "$target/lib64/"
install -m644 output/lib64/hw/mapper.minigbm.so "$target/lib64/hw/"
install -m644 output/SHA256SUMS output/*.needed "$target/"

%check
(cd output && sha256sum --check --strict SHA256SUMS)

%files
%license output/MINIGBM-LICENSE android-platform/LICENSE android-platform/inputs/notices/LLVM-NOTICE.txt
%{_datadir}/%{name}

%changelog
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 17.0.0-2
- Match Soong's HIDL RTTI and libutils settings.

* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 17.0.0-1
- Build the Android MSM allocator service, Mapper 5 and Gralloc4 utilities.

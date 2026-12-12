Name:           uke-host-gpt
Version:        1.0.0
Release:        1%{?dist}
Summary:        Native PC GPT planner for the Uke Fastboot installer
License:        MIT AND Zlib AND 0BSD AND BSD-3-Clause AND Apache-2.0 AND LGPL-2.1-or-later AND (GPL-3.0-or-later WITH GCC-exception-3.1)
URL:            https://github.com/MCC45TR/uke-fedora-builder
Source0:        %{name}-%{version}.tar.xz
Source1:        https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz
ExclusiveArch:  x86_64 aarch64
BuildRequires:  gcc-c++ cmake ninja-build binutils make perl perl-Text-Template
BuildRequires:  glibc-static libstdc++-static
BuildRequires:  zlib-ng-compat-devel zlib-ng-compat-static xz-devel xz-static libzstd-devel libzstd-static
BuildRequires:  bash coreutils diffutils findutils util-linux jq zip unzip gzip

%description
The Uke Fastboot installer uses the native recoveryctl GPT planning engine on
the PC. This executable contains the libraries it needs so the installer can
run on Linux hosts and in Windows Subsystem for Linux.

%prep
%autosetup
printf '%%s  %%s\n' 809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03 %{SOURCE1} | sha256sum -c --strict
tar -xzf %{SOURCE1}

%build
%set_build_flags
export LC_ALL=C
ssl="$PWD/openssl-3.5.10"
(
    cd "$ssl"
    ./config no-shared no-dso no-module no-tests
    make %{?_smp_mflags} build_libs
)
cmake -S src/device/xiaomi/uke/recoveryctl -B build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF \
    -DUKE_JSONCPP_SOURCE="$PWD/jsoncpp" -DOPENSSL_USE_STATIC_LIBS=ON \
    -DOPENSSL_INCLUDE_DIR="$ssl/include" -DOPENSSL_CRYPTO_LIBRARY="$ssl/libcrypto.a" -DOPENSSL_SSL_LIBRARY="$ssl/libssl.a" \
    -DZLIB_LIBRARY_RELEASE=%{_libdir}/libz.a -DZLIB_LIBRARY_DEBUG=%{_libdir}/libz.a \
    -DLIBLZMA_LIBRARY_RELEASE=%{_libdir}/liblzma.a -DLIBLZMA_LIBRARY_DEBUG=%{_libdir}/liblzma.a \
    -DUKE_ZSTD_LIBRARY=%{_libdir}/libzstd.a \
    -DCMAKE_EXE_LINKER_FLAGS="$LDFLAGS -static -no-pie"
cmake --build build --parallel %{?_smp_build_ncpus} --target uke-recoveryctl

%check
readelf -lW build/uke-recoveryctl > build/program-headers.txt
readelf -dW build/uke-recoveryctl > build/dynamic-section.txt
if grep -Eq 'INTERP|NEEDED' build/program-headers.txt build/dynamic-section.txt; then exit 1; fi
for sector in 512 4096; do
    RECOVERYCTL="$PWD/build/uke-recoveryctl" TEST_GPT_SECTOR_SIZE=$sector bash tests/fastboot-installer-request.sh
done

%install
install -Dpm755 build/uke-recoveryctl %{buildroot}%{_libexecdir}/%{name}/uke-recoveryctl
install -Dpm644 source-identity.json %{buildroot}%{_datadir}/%{name}/source-identity.json
install -Dpm644 LICENSE %{buildroot}%{_licensedir}/%{name}/Uke-Recoveryctl.txt
install -Dpm644 jsoncpp/LICENSE %{buildroot}%{_licensedir}/%{name}/JsonCpp.txt
install -Dpm644 openssl-3.5.10/LICENSE.txt %{buildroot}%{_licensedir}/%{name}/OpenSSL.txt

%files
%license %{_licensedir}/%{name}/
%{_libexecdir}/%{name}/
%{_datadir}/%{name}/

%changelog
* Sat Dec 12 2026 Uke Maintainers <75160848+MCC45TR@users.noreply.github.com> - 1.0.0-1
- Package the portable Fastboot GPT planner for x86-64 and ARM64 PCs.

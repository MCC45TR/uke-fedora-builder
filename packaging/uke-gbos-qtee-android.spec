Name:           uke-gbos-qtee-android
Version:        0.1.0
Release:        1%{?dist}
Summary:        Android AArch64 QTEE client and native transport artifacts
License:        MIT AND BSD-2-Clause AND BSD-3-Clause
Source0:        %{name}-%{version}.tar.gz
ExclusiveArch:  aarch64
BuildRequires:  bash
BuildRequires:  binutils
BuildRequires:  clang
BuildRequires:  lld
AutoReqProv:    no

%global debug_package %{nil}
%global __os_install_post %{nil}

%description
Carries the Android ELF transport cohort and its Bionic linker smoke
entry point as data for the GooglebookOS image builder.

%prep
%autosetup

%build
bash build-qtee-android.sh inputs output

%install
install -d %{buildroot}%{_datadir}/%{name}
install -m644 output/lib*.so output/SHA256SUMS inputs/sources.tsv \
    %{buildroot}%{_datadir}/%{name}/
install -m755 output/loader-smoke %{buildroot}%{_datadir}/%{name}/

%check
(cd output; sha256sum --check --strict SHA256SUMS)
readelf --dyn-syms --wide output/libukeqtee-client.so | grep -Eq ' UkeTz_getClientEnvObject$'
readelf -d output/libukeqtee-client.so | grep -Fq '[libminkdescriptor.so]'
readelf -l output/loader-smoke | grep -Fq '/apex/com.android.runtime/bin/linker64'

%files
%license LICENSE inputs/notices/*
%{_datadir}/%{name}

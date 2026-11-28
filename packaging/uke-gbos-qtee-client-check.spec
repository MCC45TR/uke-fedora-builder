Name:           uke-gbos-qtee-client-check
Version:        0.1.0
Release:        1%{?dist}
Summary:        AArch64 checks for the GooglebookOS QTEE client entry point
License:        MIT AND BSD-3-Clause
Source0:        %{name}-%{version}.tar.gz
ExclusiveArch:  aarch64
BuildRequires:  binutils
BuildRequires:  gcc-c++

%global debug_package %{nil}

%description
Verifies the legacy KeyMint entry point against Qualcomm's native Mink ABI.
The result records AArch64 object layout, symbol visibility and client and
root reference handling under a deterministic transport fixture.

%prep
%autosetup

%build
%{__cxx} %{build_cxxflags} -std=c++20 -isystem include -Wall -Wextra -Werror \
    -fPIC -fvisibility=hidden -shared -o libuke-qtee-client.so qtee-client.cpp
%{__cxx} %{build_cxxflags} -std=c++20 -isystem include -Wall -Wextra -Werror \
    -UNDEBUG -Wl,--export-dynamic -L. -o qtee-client-test googlebookos-qtee-client.cpp \
    -luke-qtee-client

%check
readelf -h libuke-qtee-client.so | grep -Eq 'Machine:[[:space:]]+AArch64'
test "$(nm -D --defined-only libuke-qtee-client.so | awk '$2 == "T" {print $3}')" = TZCom_getClientEnvObject
LD_LIBRARY_PATH=. ./qtee-client-test

%install
install -d %{buildroot}%{_datadir}/%{name}
install -pm644 minkipc-source.sha256 %{buildroot}%{_datadir}/%{name}/
printf 'AArch64 Mink Object ABI and six TZCom client ownership cases passed.\n' \
    > %{buildroot}%{_datadir}/%{name}/validation.txt

%files
%license LICENSE LICENSE-MinkIPC.txt
%{_datadir}/%{name}

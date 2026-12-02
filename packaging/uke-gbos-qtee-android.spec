Name:           uke-gbos-qtee-android
Version:        0.4.0
Release:        1%{?dist}
Summary:        Android AArch64 QTEE client, listener service and transport artifacts
License:        MIT AND BSD-2-Clause AND BSD-3-Clause
Source0:        %{name}-%{version}.tar.gz
ExclusiveArch:  aarch64
BuildRequires:  bash
BuildRequires:  binutils
BuildRequires:  clang
BuildRequires:  gcc-c++
BuildRequires:  lld
BuildRequires:  patch
AutoReqProv:    no

%global debug_package %{nil}
%global __os_install_post %{nil}

%description
Carries the Android ELF transport cohort, native listener daemon and
Bionic linker smoke entry point as data for the GooglebookOS image builder.

%prep
%autosetup

%build
bash build-qtee-android.sh inputs output

%install
install -d %{buildroot}%{_datadir}/%{name}
install -m644 output/lib*.so output/SHA256SUMS inputs/sources.tsv \
    %{buildroot}%{_datadir}/%{name}/
install -m755 output/loader-smoke output/uke-qtee-listenerd %{buildroot}%{_datadir}/%{name}/

%check
(cd output; sha256sum --check --strict SHA256SUMS)
readelf --dyn-syms --wide output/libukeqtee-client.so | grep -Eq ' UkeTz_getClientEnvObject$'
readelf -d output/libukeqtee-client.so | grep -Fq '[libminkdescriptor.so]'
readelf -l output/loader-smoke | grep -Fq '/apex/com.android.runtime/bin/linker64'
g++ -std=c++20 -Wall -Wextra -Werror -Iinputs/minkadaptor/include \
    inputs/qtee-client.cpp inputs/qtee-client-test.cpp -o qtee-client-test
./qtee-client-test
g++ -std=c++20 -Wall -Wextra -Werror -Iinputs/qcomtee/src \
    inputs/qtee-endpoint.cpp inputs/qtee-endpoint-test.cpp \
    -Wl,--wrap=opendir,--wrap=open,--wrap=fstat,--wrap=ioctl,--wrap=close -o qtee-endpoint-test
./qtee-endpoint-test
g++ -std=c++20 -Wall -Wextra -Werror -Iinputs/minkadaptor/include \
    -Dmain=uke_qtee_listener_main -c inputs/qtee-listenerd.cpp -o qtee-listenerd-test.o
gcc -std=c17 -Wall -Wextra -Werror -c inputs/qtee-listener-oem.c -o qtee-listener-oem-test.o
g++ -std=c++20 -Wall -Wextra -Werror -Iinputs/minkadaptor/include \
    qtee-listenerd-test.o qtee-listener-oem-test.o inputs/qtee-listenerd-test.cpp -pthread \
    -Wl,--wrap=dlopen,--wrap=dlsym,--wrap=prctl,--wrap=setgid,--wrap=setuid,--wrap=capset,--wrap=pause \
    -o qtee-listenerd-test
./qtee-listenerd-test

%files
%license LICENSE inputs/notices/*
%{_datadir}/%{name}

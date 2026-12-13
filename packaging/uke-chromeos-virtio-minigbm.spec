Name:           uke-chromeos-virtio-minigbm
Version:        0.0.1
Release:        2%{?dist}
Summary:        R158 minigbm library for the AArch64 ChromeOS VirGL test
License:        BSD-3-Clause
URL:            https://chromium.googlesource.com/chromiumos/platform/minigbm/
%global minigbm_commit a2d42f09d696b04e6ded5ad38596d8554ffd8988
%global common_mk_commit da3d968f0d98043110f6a2200807987d1e80e389
Source0:        %{url}+archive/%{minigbm_commit}.tar.gz#/minigbm-%{minigbm_commit}.tar.gz
Source1:        fedora-42-aarch64-gallium-sysroot.tar.xz
Source2:        chromeos-common.mk
Source3:        chromeos-r158-minigbm-abi.txt
Patch0:        chromeos-minigbm-virgl-packed-transfer.patch
ExclusiveArch:  aarch64
AutoReqProv:    no
BuildRequires:  binutils
BuildRequires:  clang
BuildRequires:  compiler-rt
BuildRequires:  cpio
BuildRequires:  lld
BuildRequires:  make
BuildRequires:  pkgconf-pkg-config
BuildRequires:  rpm-build

%global toolchain clang
%global _lto_cflags %{nil}
%global debug_package %{nil}

%description
Build the R158 libgbm ABI for the ChromeOS virtual display test with the
VirGL and MSM backends. The candidate library is an image composition
input under /usr/share. The runtime provider remains the ChromeOS image's
library unless the test explicitly binds the candidate.

%prep
printf '%%s  %%s\n' fccb66f06ff3959ec04bb2e7eb50797698bc69e95dd60e90ae3108ea57f09ca7 %{SOURCE0} | sha256sum --check --strict -
printf '%%s  %%s\n' cc02f4bd1c09a952375e0aee36514a663158934d6e4d385046f83999f697c512 %{SOURCE1} | sha256sum --check --strict -
printf '%%s  %%s\n' 3599b21af6ec19d7887e1bc5ec7ef58a5453ea6462d8e4d84ef8223062fdb3f6 %{SOURCE2} | sha256sum --check --strict -
%setup -c
install -m644 %{SOURCE2} common.mk
%patch -P 0 -p1
tar -xf %{SOURCE1}
(cd f42-rpms && sha256sum --check --strict SHA256SUMS)
mkdir sysroot
for input in f42-rpms/*.rpm; do
    rpm2cpio "$input" > sysroot.cpio
    (cd sysroot && cpio -id --quiet --no-absolute-filenames < ../sysroot.cpio)
done
rm sysroot.cpio
mv sysroot/lib64/libgcc_s*.so.1 sysroot/usr/lib64/
ln -s libgcc_s.so.1 sysroot/usr/lib64/libgcc_s.so
rmdir sysroot/lib64
ln -s usr/lib64 sysroot/lib64
ln -s usr/lib sysroot/lib

%build
sysroot="$PWD/sysroot"
export PKG_CONFIG_SYSROOT_DIR="$sysroot"
export PKG_CONFIG_LIBDIR="$sysroot/usr/lib64/pkgconfig"
unset PKG_CONFIG_PATH
target="--target=aarch64-redhat-linux-gnu --sysroot=$sysroot --gcc-toolchain=$sysroot/usr"
export CC=clang CXX=clang++
export CPPFLAGS='-DDRV_MSM -DDRV_VIRGL -DDRI_DRIVER_DIR=\"/usr/lib64/dri\"'
export CFLAGS="$target"
export LDFLAGS="$target -fuse-ld=lld --rtlib=compiler-rt --unwindlib=none -Wl,-z,defs -Wl,-rpath-link,$sysroot/usr/lib64"
export LDLIBS=-ldl
mkdir build
make %{?_smp_mflags} OUT="$PWD/build" NOSTRIP=1 DRV_VIRGL=1 all

%install
dest=%{buildroot}%{_datadir}/%{name}
install -Dm644 build/libminigbm.so.1.0.0 "$dest/libminigbm.so.1.0.0"
%{__strip} --strip-unneeded "$dest/libminigbm.so.1.0.0"
printf '%%s\n' %{minigbm_commit} > "$dest/minigbm.commit"
printf '%%s\n' %{common_mk_commit} > "$dest/platform2-common.commit"
install -m644 f42-rpms/SHA256SUMS "$dest/fedora-42-sysroot.sha256"
(cd "$dest" && sha256sum libminigbm.so.1.0.0 minigbm.commit platform2-common.commit fedora-42-sysroot.sha256 > SHA256SUMS)

%check
lib=%{buildroot}%{_datadir}/%{name}/libminigbm.so.1.0.0
readelf -h "$lib" | grep -E 'Machine:[[:space:]]+AArch64$'
readelf -d "$lib" > dynamic
grep -Eq '\(SONAME\).*\[libgbm\.so\.1\]$' dynamic
! grep -Eq '\((RPATH|RUNPATH)\)' dynamic
sed -nE 's/.*\(NEEDED\).*\[(.*)\]/\1/p' dynamic | sort > needed
grep -Fxq libc.so.6 needed
grep -Fxq libdrm.so.2 needed
if grep -Ev '^(ld-linux-aarch64\.so\.1|libc\.so\.6|libdrm\.so\.2)$' needed; then
    exit 1
fi
readelf --dyn-syms --wide "$lib" > symbols
awk '$7 != "UND" && $6 == "DEFAULT" && $8 ~ /^(gbm_|minigbm_)/ { print $8 }' symbols | sort -u > exports
diff -u %{SOURCE3} exports
readelf --symbols --wide build/libminigbm.so.1.0.0 > build-symbols
for backend in virtgpu_virgl backend_msm; do
    grep -Eq "[[:space:]]$backend$" build-symbols
done
readelf --version-info --wide "$lib" > versions
newest=$(sed -nE 's/.*Name: GLIBC_([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/p' versions | sort -V | tail -1)
test -n "$newest"
test "$(printf '%%s\n' 2.41 "$newest" | sort -V | tail -1)" = 2.41
(cd %{buildroot}%{_datadir}/%{name} && sha256sum --check --strict SHA256SUMS)

%files
%license LICENSE
%{_datadir}/%{name}

%changelog
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 0.0.1-2
- Pass the MSM dl dependency to the linker and preserve the DRI path literal.
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 0.0.1-1
- Keep packed RGB VirGL transfers at the base mip level.

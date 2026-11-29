Name:           uke-chromeos-virtio-mesa
Version:        24.3.0
Release:        1%{?dist}
Summary:        AArch64 Gallium VirGL for the ChromeOS R158 virtual display test
License:        MIT AND BSD-3-Clause AND SGI-B-2.0
URL:            https://chromium.googlesource.com/chromiumos/third_party/mesa/
%global mesa_commit 4a7983b2a1c8adb124404f8331b596a64fb000f2
Source0:        %{url}+archive/%{mesa_commit}.tar.gz#/mesa-%{mesa_commit}.tar.gz
ExclusiveArch:  aarch64
AutoReqProv:    no
BuildRequires:  binutils
BuildRequires:  bison
BuildRequires:  clang
BuildRequires:  expat-devel
BuildRequires:  flex
BuildRequires:  gcc-c++
BuildRequires:  libcxx-devel
BuildRequires:  libcxxabi-devel
BuildRequires:  libdrm-devel
BuildRequires:  lld
BuildRequires:  meson
BuildRequires:  ninja-build
BuildRequires:  pkgconf-pkg-config
BuildRequires:  python3-mako
BuildRequires:  python3-packaging
BuildRequires:  python3-pyyaml
BuildRequires:  zlib-ng-compat-devel

%global toolchain clang
%global _lto_cflags %{nil}
%global debug_package %{nil}

%description
Builds Gallium from the ChromeOS R158 Mesa revision with VirGL and
Softpipe for the temporary AArch64 QEMU test profile. The artifact is
stored under /usr/share for offline ABI checks and image composition.

%prep
printf '%%s  %%s\n' 7226c51c599b5777e7fa46037f4edbbb8bb9d97c2d9ac105abaea37f68fbd0c3 %{SOURCE0} | sha256sum --check --strict -
%setup -c

%build
python3 -c 'from packaging.version import Version; import mako, yaml; assert Version(mako.__version__) >= Version("0.8.0")'
CC=clang CXX=clang++ meson setup build \
    --buildtype=release --wrap-mode=nodownload --prefix=%{_prefix} --libdir=%{_lib} \
    -Dcpp_args=-stdlib=libc++ -Dcpp_link_args=-stdlib=libc++ \
    -Dplatforms=[] -Dglx=disabled -Dvulkan-drivers=[] \
    -Degl=enabled -Dgbm=enabled -Dgles1=disabled -Dgles2=enabled \
    -Dglvnd=disabled -Dshared-glapi=enabled -Dunversion-libgallium=true \
    -Dgallium-drivers=virgl,softpipe -Dllvm=disabled \
    -Dvideo-codecs=[] -Dvalgrind=disabled -Dlibunwind=disabled \
    -Dperfetto=false -Dzstd=disabled
ninja -C build %{?_smp_mflags} src/gallium/targets/dri/libgallium_dri.so

%install
dest=%{buildroot}%{_datadir}/%{name}
install -Dm644 build/src/gallium/targets/dri/libgallium_dri.so "$dest/libgallium_dri.so"
printf '%%s\n' %{mesa_commit} > "$dest/mesa.commit"
(cd "$dest" && sha256sum libgallium_dri.so mesa.commit > SHA256SUMS)

%check
lib=build/src/gallium/targets/dri/libgallium_dri.so
readelf -h "$lib" | grep -E 'Machine:[[:space:]]+AArch64$'
readelf --dyn-syms --wide "$lib" > exports
for symbol in driCreateNewScreen3 driGetAPIMask driDestroyScreen; do
    grep -E "[[:space:]]${symbol}(@@[^[:space:]]+)?$" exports
done
readelf --symbols --wide "$lib" > symbols
grep -E '[[:space:]]virgl_create_screen$' symbols
readelf --version-info --wide "$lib" > versions
newest=$(sed -nE 's/.*Name: GLIBC_([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/p' versions | sort -V | tail -1)
test -n "$newest"
test "$(printf '%%s\n' 2.41 "$newest" | sort -V | tail -1)" = 2.41
(cd %{buildroot}%{_datadir}/%{name} && sha256sum --check --strict SHA256SUMS)

%files
%license docs/license.rst
%{_datadir}/%{name}

%changelog
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 24.3.0-1
- Build the ChromeOS R158 Gallium test library with VirGL.

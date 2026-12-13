Name:           uke-chromeos-virtio-mesa
Version:        24.3.0
Release:        4%{?dist}
Summary:        AArch64 Gallium VirGL for the ChromeOS R158 virtual display test
License:        MIT AND BSD-3-Clause AND SGI-B-2.0
URL:            https://chromium.googlesource.com/chromiumos/third_party/mesa/
%global mesa_commit 4a7983b2a1c8adb124404f8331b596a64fb000f2
Source0:        %{url}+archive/%{mesa_commit}.tar.gz#/mesa-%{mesa_commit}.tar.gz
Source1:        fedora-42-aarch64-gallium-sysroot.tar.xz
ExclusiveArch:  aarch64
AutoReqProv:    no
BuildRequires:  binutils
BuildRequires:  bison
BuildRequires:  clang
BuildRequires:  compiler-rt
BuildRequires:  cpio
BuildRequires:  flex
BuildRequires:  lld
BuildRequires:  meson
BuildRequires:  ninja-build
BuildRequires:  patchelf
BuildRequires:  pkgconf-pkg-config
BuildRequires:  python3-mako
BuildRequires:  python3-packaging
BuildRequires:  python3-pyyaml
BuildRequires:  rpm-build

%global toolchain clang
%global _lto_cflags %{nil}
%global debug_package %{nil}

%description
Builds Gallium from the ChromeOS R158 Mesa revision with VirGL and
Softpipe for the temporary AArch64 QEMU test profile. A Fedora 42
build-only sysroot matches the glibc ABI level of R158. The artifact is
stored under /usr/share for offline ABI checks and image composition.

%prep
printf '%%s  %%s\n' 7226c51c599b5777e7fa46037f4edbbb8bb9d97c2d9ac105abaea37f68fbd0c3 %{SOURCE0} | sha256sum --check --strict -
printf '%%s  %%s\n' cc02f4bd1c09a952375e0aee36514a663158934d6e4d385046f83999f697c512 %{SOURCE1} | sha256sum --check --strict -
%setup -c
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
python3 -c 'from packaging.version import Version; import mako, yaml; assert Version(mako.__version__) >= Version("0.8.0")'
sysroot="$PWD/sysroot"
cat > target.ini <<EOF
[constants]
root = '$sysroot'
target_args = ['--target=aarch64-redhat-linux-gnu', '--sysroot=' + root, '--gcc-toolchain=' + root + '/usr']
target_links = ['-fuse-ld=lld', '--rtlib=compiler-rt', '--unwindlib=libgcc', '-Wl,-rpath-link,' + root + '/usr/lib64']

[binaries]
c = 'clang'
cpp = 'clang++'
ar = 'ar'
pkg-config = 'pkg-config'

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[properties]
sys_root = root
pkg_config_libdir = [root + '/usr/lib64/pkgconfig']
needs_exe_wrapper = true

[built-in options]
c_args = target_args
cpp_args = target_args + ['-stdlib=libc++']
c_link_args = target_args + target_links
cpp_link_args = target_args + target_links + ['-stdlib=libc++']
EOF
env -u PKG_CONFIG_PATH CC=clang CXX=clang++ meson setup build --cross-file target.ini \
    --buildtype=release --wrap-mode=nodownload --prefix=%{_prefix} --libdir=%{_lib} \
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
patchelf --remove-rpath "$dest/libgallium_dri.so"
%{__strip} --strip-unneeded "$dest/libgallium_dri.so"
printf '%%s\n' %{mesa_commit} > "$dest/mesa.commit"
install -m644 f42-rpms/SHA256SUMS "$dest/fedora-42-sysroot.sha256"
(cd "$dest" && sha256sum libgallium_dri.so mesa.commit fedora-42-sysroot.sha256 > SHA256SUMS)

%check
lib=%{buildroot}%{_datadir}/%{name}/libgallium_dri.so
readelf -h "$lib" | grep -E 'Machine:[[:space:]]+AArch64$'
readelf --dyn-syms --wide "$lib" > exports
for symbol in driCreateNewScreen3 driGetAPIMask driDestroyScreen; do
    grep -E "[[:space:]]${symbol}(@@[^[:space:]]+)?$" exports
done
readelf --symbols --wide build/src/gallium/targets/dri/libgallium_dri.so > symbols
grep -E '[[:space:]]virgl_create_screen$' symbols
readelf --version-info --wide "$lib" > versions
newest=$(sed -nE 's/.*Name: GLIBC_([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/p' versions | sort -V | tail -1)
test -n "$newest"
test "$(printf '%%s\n' 2.41 "$newest" | sort -V | tail -1)" = 2.41
readelf -d "$lib" > dynamic
if grep -Eq '\((RPATH|RUNPATH)\)' dynamic; then
    exit 1
fi
(cd %{buildroot}%{_datadir}/%{name} && sha256sum --check --strict SHA256SUMS)

%files
%license docs/license.rst
%{_datadir}/%{name}

%changelog
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 24.3.0-4
- Remove the build search path and check the packaged library.
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 24.3.0-3
- Link the target unwinder from the same sysroot.
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 24.3.0-2
- Use a checked AArch64 build sysroot for the ChromeOS R158 glibc ABI.
* Sun Nov 29 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 24.3.0-1
- Build the ChromeOS R158 Gallium test library with VirGL.

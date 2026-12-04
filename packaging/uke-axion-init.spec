Name:           uke-axion-init
Version:        1.0.0
Release:        1%{?dist}
Summary:        AxionOS ARM64 second-stage init for the Senemos system image
License:        Apache-2.0 AND Apache-2.0 WITH LLVM-exception AND BSD-2-Clause AND BSD-3-Clause AND MIT AND Unicode-3.0 AND Zlib
SourceLicense:  Apache-2.0 AND MIT
URL:            https://github.com/AxionAOSP/android_system_core
Source0:        %{name}-%{version}.tar.gz
Source1:        repo-v2.67
ExclusiveArch:  aarch64
AutoReqProv:    no

BuildRequires:  bash bc bison binutils bzip2 coreutils curl diffutils file findutils flex gawk
BuildRequires:  gcc gcc-c++ git-core git-lfs gnupg2 gnupg2-verify hostname jq libxml2 libxslt make patch perl
BuildRequires:  procps-ng python3 rsync tar unzip util-linux which xz zip zlib-devel

%global debug_package %{nil}
%global __os_install_post %{nil}

%description
Carries the rebuilt Android second-stage init as an image-builder input.
The package includes the pinned AxionOS source manifest, native build
receipt and notice generated from Soong's license metadata.

%prep
%autosetup
printf '%%s  %%s\n' 1211b57b57e4122a9c546295a59b37d24068f1164d0e87bef096d5323c413e4f "%{SOURCE1}" |
    sha256sum --check --strict

%build
axion=src/device/axionos
export UKE_SOONG_COPR_PROC=1
bash "$axion/check-uke-init-sandbox.sh"
bash "$axion/fetch-uke-init-host-inputs.sh" native-inputs
bash "$axion/fetch-uke-init-platform.sh" "%{SOURCE1}" platform 25769803776 200000 10800 --batch-storage
bash "$axion/build-uke-init-second-stage.sh" platform native-inputs/repos native-inputs/java build-root output
(cd output; sha256sum init init-build.json resolved-manifest.xml NOTICE > SHA256SUMS)

%install
install -d -m755 "%{buildroot}%{_datadir}/%{name}"
install -m755 output/init "%{buildroot}%{_datadir}/%{name}/"
install -m644 output/init-build.json output/resolved-manifest.xml \
    "%{buildroot}%{_datadir}/%{name}/"
install -Dm644 output/NOTICE "%{buildroot}%{_licensedir}/%{name}/NOTICE"
install -Dm644 LICENSE "%{buildroot}%{_licensedir}/%{name}/LICENSE"
(cd "%{buildroot}%{_datadir}/%{name}"; sha256sum init init-build.json resolved-manifest.xml > SHA256SUMS)

%check
(cd output; sha256sum --check --strict SHA256SUMS)
profile=src/device/axionos/uke-2.9-20261123
cmp -- "$profile/init-platform-lock.xml" output/resolved-manifest.xml
jq -e --arg init "$(sha256sum < output/init | cut -d' ' -f1)" \
    --arg manifest "$(sha256sum < output/resolved-manifest.xml | cut -d' ' -f1)" \
    --arg notice "$(sha256sum < output/NOTICE | cut -d' ' -f1)" \
    --arg native "$(sha256sum < "$profile/init-native-host-lock.json" | cut -d' ' -f1)" \
    --slurpfile source "$profile/init-source.json" '
    .schema_version == 1 and .target == "init_second_stage" and .spoof_safetynet == false and
    .build_product == {product:"aosp_arm64",release:"bp4a",variant:"user"} and
    .init_sha256 == $init and .source == $source[0] and .source.platform_manifest_sha256 == $manifest and
    .resolved_manifest_sha256 == $manifest and .notice_sha256 == $notice and
    .native_host.lock_sha256 == $native
' output/init-build.json > /dev/null

%files
%license %{_licensedir}/%{name}/LICENSE
%license %{_licensedir}/%{name}/NOTICE
%{_datadir}/%{name}

%changelog
* Thu Dec 03 2026 MCC45TR <75160848+MCC45TR@users.noreply.github.com> - 1.0.0-1
- Build the pinned AxionOS second-stage init for the Senemos system image.

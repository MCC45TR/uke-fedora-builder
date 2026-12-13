Name:           uke-senemos-dtbo
Version:        1.0
Release:        1%{?dist}
Summary:        Source-built common Uke board, camera and display DTBO
License:        MIT AND Apache-2.0 AND BSD-3-Clause AND BSD-2-Clause AND GPL-2.0-only AND GPL-2.0-or-later
URL:            https://github.com/MCC45TR/uke-fedora-builder
Source0:        %{name}-%{version}.tar.xz
Source1:        source-identity.json
Source2:        dtbo-upstream.tar.xz
Source3:        dtbo-merge-upstream.tar.xz
Source4:        oem-dt-source.tar.xz
ExclusiveArch:  aarch64
%global debug_package %{nil}
BuildRequires:  gcc binutils dtc libfdt-devel bash jq coreutils findutils diffutils util-linux ShellCheck
Provides:       uke-dtbo(source-cohort-v1) = 1

%description
One common Uke DTBO compiled from pinned public OEM board, camera and display
sources on native AArch64 COPR workers. It retains original source notices and
source/build identities. Storage capacity does not select a different DTBO.

This data package provides the payload for coordinated boot updates. It adds
no boot daemon or independent slot manager. DNF installation alone does not
write physical partitions: the existing Uke boot-update owner must qualify the
running kernel, vendor_boot, recovery and A/B trial before consuming a payload.
Source compilation and RPM signatures do not establish physical acceptance or
OEM verified boot.

%prep
%autosetup
mkdir upstream
tar -xJf %{SOURCE2} -C upstream
mkdir merge-upstream
tar -xJf %{SOURCE3} -C merge-upstream
mkdir oem
tar -xJf %{SOURCE4} -C oem
test "$(uname -m)" = aarch64

%build
%set_build_flags
mkdir build
# Original upstream C and POSIX sysdeps; original distribution libfdt provider.
gcc $CFLAGS -std=c11 -D_GNU_SOURCE -Wall -Wextra \
    -Iupstream/utils/src -Iupstream/sysdeps/include -Iupstream/external-dtc/libfdt \
    upstream/utils/src/{dt_table,mkdtimg,mkdtimg_cfg_create,mkdtimg_core,mkdtimg_create,mkdtimg_dump}.c \
    upstream/sysdeps/libufdt_sysdeps_posix.c upstream/external-dtc/libfdt/acpi.c \
    -o build/mkdtimg $LDFLAGS -lfdt
# The distribution lacks the Qualcomm overlay-to-overlay merge API. Build its
# original private host library; do not replace the Fedora runtime provider.
mkdir build/merge-objects
# Upstream Makefile version 1.7.0 with a reproducible source-commit suffix.
printf '#define DTC_VERSION "DTC 1.7.0-c1197f56b8f4"\n' > build/merge-objects/version_gen.h
for source in fdt fdt_ro fdt_wip fdt_sw fdt_rw fdt_strerror fdt_empty_tree \
    fdt_addresses fdt_overlay fdt_check acpi; do
    gcc $CFLAGS -std=c11 -D_GNU_SOURCE -Imerge-upstream/libfdt \
        -c "merge-upstream/libfdt/$source.c" -o "build/merge-objects/$source.o"
done
gcc $CFLAGS -std=c11 -D_GNU_SOURCE -Imerge-upstream -Imerge-upstream/libfdt \
    -Ibuild/merge-objects merge-upstream/fdtoverlaymerge.c merge-upstream/util.c \
    build/merge-objects/*.o -o build/fdtoverlaymerge $LDFLAGS

# Receipts consumed by %%install must exist before that RPM stage.
bash -n src/image/inspect-dtbo-reference.sh src/image/build-uke-dt-cohort.sh tests/dtbo-producer.sh tests/dtbo-merge.sh
shellcheck src/image/inspect-dtbo-reference.sh src/image/build-uke-dt-cohort.sh tests/dtbo-producer.sh tests/dtbo-merge.sh
bash tests/dtbo-producer.sh build/mkdtimg src/image/inspect-dtbo-reference.sh build/native-dtbo.json
bash tests/dtbo-merge.sh build/fdtoverlaymerge build/mkdtimg build/native-dtbo-merge.json
bash src/image/build-uke-dt-cohort.sh oem packaging/dtbo-oem-source.json build/mkdtimg build/fdtoverlaymerge build/cohort
bash src/image/inspect-dtbo-reference.sh build/cohort/dtbo.img build/cohort/vendor-dtbs.img > build/native-oem-dt-inventory.json
jq -e '.native_architecture=="aarch64" and .version_zero_layout_verified and .malformed_inventory_cases_refused==10' build/native-dtbo.json
sha256sum src/image/inspect-dtbo-reference.sh src/image/build-uke-dt-cohort.sh tests/dtbo-producer.sh tests/dtbo-merge.sh \
    packaging/dtbo-tools-source.json packaging/dtbo-merge-source.json packaging/dtbo-oem-source.json packaging/uke-dtbo-tools-source-check.spec > build/project-native-sha256.txt
find upstream -type f -print0 | sort -z | xargs -0 sha256sum > build/upstream-native-sha256.txt
find merge-upstream -type f -print0 | sort -z | xargs -0 sha256sum > build/merge-upstream-native-sha256.txt
find oem -type f -print0 | sort -z | xargs -0 sha256sum > build/oem-native-sha256.txt
find oem -type l -printf '%%P\t%%l\n' | sort > build/oem-native-symlinks.txt
sha256sum build/cohort/{dtbo.img,vendor-dtbs.img,source-cohort.json} > build/oem-payload-sha256.txt
rpm -q gcc dtc libfdt libfdt-devel ShellCheck glibc > build/distribution-tools.txt
# Full original notices, including those embedded in C/header files.
tar --sort=name --mtime=@1794700800 --owner=0 --group=0 --numeric-owner \
    -cJf build/upstream-notices.tar.xz -C upstream .
tar --sort=name --mtime=@1794700800 --owner=0 --group=0 --numeric-owner \
    -cJf build/merge-upstream-notices.tar.xz -C merge-upstream .
tar --sort=name --mtime=@1794700800 --owner=0 --group=0 --numeric-owner \
    -cJf build/oem-original-sources.tar.xz -C oem .

%check
jq -e '.version_zero_layout_verified and .payload_bytes_preserved and .repeat_output_identical and .malformed_inventory_cases_refused==10' build/native-dtbo.json
jq -e '.cross_layer_phandles_resolved and .board_root_metadata_preserved and .missing_layer_application_refused' build/native-dtbo-merge.json
sha256sum -c build/project-native-sha256.txt
sha256sum -c build/upstream-native-sha256.txt
sha256sum -c build/merge-upstream-native-sha256.txt
sha256sum -c build/oem-native-sha256.txt
sha256sum -c build/oem-payload-sha256.txt
jq -e '.common_dtbo and .base_count==4 and .overlay_applies_to_all_bases and .missing_camera_platform_refused and (.boot_qualified|not)' build/cohort/source-cohort.json
jq -e '(.dtbo.entries|length)==1 and (.vendor_dtb_section.bases|length)==4 and .dtbo.entries[0].root.board_id_cells==[8,0]' build/native-oem-dt-inventory.json

# Reproduction of the independently qualified source-cohort output is required.
jq -e '.build_id==11330838 and .native_architecture=="aarch64" and .source_inputs==123 and .native_source_cohort_qualified and (.physical_update_qualified|not)' packaging/dtbo-source-qualification.json
expected=$(jq -er .dtbo_sha256 packaging/dtbo-source-qualification.json)
printf '%s  %s\n' "$expected" build/cohort/dtbo.img | sha256sum -c --strict -
expected=$(jq -er .vendor_dtb_section_sha256 packaging/dtbo-source-qualification.json)
printf '%s  %s\n' "$expected" build/cohort/vendor-dtbs.img | sha256sum -c --strict -

%install
install -d %{buildroot}%{_prefix}/lib/senemos/dtbo
install -m0644 build/cohort/{dtbo.img,source-cohort.json} %{buildroot}%{_prefix}/lib/senemos/dtbo/
install -m0644 %{SOURCE1} %{buildroot}%{_prefix}/lib/senemos/dtbo/source-identity.json
install -m0644 packaging/dtbo-source-qualification.json %{buildroot}%{_prefix}/lib/senemos/dtbo/source-qualification.json
install -m0644 packaging/dtbo-oem-source.json %{buildroot}%{_prefix}/lib/senemos/dtbo/oem-source.json

%files
%license LICENSE build/upstream-notices.tar.xz build/merge-upstream-notices.tar.xz build/oem-original-sources.tar.xz
%{_prefix}/lib/senemos/dtbo

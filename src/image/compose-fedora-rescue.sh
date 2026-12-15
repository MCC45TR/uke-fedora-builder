#!/usr/bin/env bash
# Isolated native AArch64 host assembly from signed RPMs. Never a tablet tool.
set -Eeuo pipefail
trap 'printf "UKE_RESCUE_COMPOSE_FAILED: line=%s status=%s\n" "$LINENO" "$?" >&2' ERR
export LC_ALL=C
umask 077
fail() { printf 'UKE_RESCUE_REJECTED: %s\n' "$*" >&2; exit 1; }
[[ $# == 0 && $(id -u) == 0 && $(uname -m) == aarch64 && -f /job/request.json && -d /cache && -f /.uke-rescue-worker ]] || fail 'expected an isolated native AArch64 root worker'
if [[ -r /proc/device-tree/compatible ]] && grep -aq 'xiaomi,uke' /proc/device-tree/compatible; then fail 'assembly on the tablet is forbidden'; fi
repo=/builder
policy=$repo/configs/images/rescue-rawhide.json
out=/job/artifacts/rescue
root=/job/rescue-root
work=/job/rescue-work
for path in "$out" "$root" "$work"; do [[ ! -e $path && ! -L $path ]] || fail 'owned output must be new'; done
for tool in dnf5 rpm rpmkeys gpg curl jq readelf mke2fs e2fsck debugfs dumpe2fs cpio mount umount; do command -v "$tool" >/dev/null; done
jq -e '.fedora_release=="rawhide" and
  (.expected_kernel_source|test("^[a-f0-9]{40}$"))' /job/request.json >/dev/null ||
    fail 'invalid channel, release or source identity in the rescue request'
# shellcheck source=../public/cohort.sh
# shellcheck disable=SC1091
source "$repo/src/public/cohort.sh"
read -r channel expected_release expected_source requested_evr requested_profile < <(
    jq -er '[.channel, .expected_kernel_release, .expected_kernel_source, .kernel_rpm_request, .kernel_profile] | @tsv' /job/request.json
)
kernel_profile=$(cohort_fastboot_profile "$requested_evr" "$expected_release" "$channel")
installed_root_profile=$(jq -er 'if has("installed_root_profile") then .installed_root_profile else "userdata" end |
    select(. == "userdata" or . == "linux" or . == "usb-console")' /job/request.json)
console_args=("$installed_root_profile")
console_units=(rescue.target)
if [[ $installed_root_profile == usb-console ]]; then
    operator_hash=/job/usb-console.password-hash
    [[ -f $operator_hash && ! -L $operator_hash ]] || fail 'private USB console enrollment is required'
    console_args+=("$operator_hash")
else
    console_units+=(uke-rescue-usb.service uke-rescue-console.service)
fi
[[ $requested_profile == "$kernel_profile" ]] || fail 'kernel profile differs from the signed release request'
(( $(df -Pk /job | awk 'NR==2{print $4}') >= 8*1024*1024 )) || fail '8GiB free required, including the operating reserve'
mkdir -p /job/artifacts
mkdir -m700 "$out" "$root" "$work"
mkdir -m0555 "$root/proc"
kernel_repo=mcc45tr/$(jq -er --arg channel "$channel" '.channels[$channel].project' "$repo/configs/public-build.json")
mounted=false
cleanup() {
    local status=$?
    trap - EXIT
    if [[ $mounted == true ]]; then umount "$root/proc" || status=1; fi
    if ((status)); then
        for log in "$work/"*.log; do [[ ! -f $log ]] || tail -n 12 "$log" >&2; done
        for log in "$out/"{units,python,filesystem,selinux}-audit.txt "$out/rescue-usb-module-closure.txt"; do
            [[ ! -f $log ]] || { printf '%s\n' "${log##*/}" >&2; tail -n 12 "$log" >&2; }
        done
    fi
    exit "$status"
}
trap cleanup EXIT
# Verify the selected signing key and the full matched kernel RPM cohort.
# shellcheck source=../public/repository-tools.sh
# shellcheck disable=SC1091
source "$repo/src/public/repository-tools.sh"
# shellcheck source=../public/cohort.sh
# shellcheck disable=SC1091
source "$repo/src/public/cohort.sh"
kernel_options=()
if [[ $installed_root_profile == linux ]]; then kernel_options+=(--standalone-rescue); fi
bash "$repo/src/public/repository-kernel.sh" "${kernel_options[@]}"
info=/job/artifacts/kernel/kernel-info.json
jq -e --arg repo "$kernel_repo" --arg release "$expected_release" --arg profile "$kernel_profile" '
  .kernel_profile==$profile and .kernel_repository==$repo and
  .kernel_rpm_signature=="verified COPR signature" and .kernel_release==$release' "$info" >/dev/null
[[ $(jq -er .kernel_source_commit "$info") == "$expected_source" ]] || fail 'kernel source differs from the qualified request'
release=$(jq -er .kernel_release "$info")
evr=$(jq -er '.rpm_version_release+.rpm_dist' "$info")
family=$(jq -er .kernel_family "$info")
core=/job/artifacts/kernel/$family-core-$evr.aarch64.rpm
[[ $evr == "$requested_evr" && -f $core ]] || fail "Missing signed kernel core"
kernel_rpms=()
seed_format=legacy
bundle=usr/lib/senemos/kernel-updates/$release
modules=usr/lib/modules/$release
if [[ $installed_root_profile == linux ]]; then
    kernel_rpms=("$core")
    # shellcheck source=rescue-debugger-files.sh
    # shellcheck disable=SC1091
    source "$repo/src/image/rescue-debugger-files.sh"
else
    mkdir "$work/kernel" /job/artifacts/super-boots
    (
        cd "$work/kernel"
        rpm2cpio "$core" | cpio -idm --quiet --no-absolute-filenames \
            "./$modules/*" "./$bundle/boot-image" "./$bundle/super-profiles.json" \
            "./$bundle/provisioning-images/*" "./$bundle/shared-signing-input/unified-boot-manifest.json"
    )
    if [[ $expected_release != 7.4.5-senemos ]]; then
        grep -aFq 'Uke ABL DT: using firmware ramoops layout' "$work/kernel/$modules/vmlinuz" ||
            fail 'signed kernel lacks the Pad 7 firmware ramoops fallback'
    fi
    bash "$repo/src/image/compose-signed-super-boots.sh" "$work/kernel/$bundle" "$work/kernel/$modules/vmlinuz" "$info" /job/artifacts/super-boots
    # shellcheck source=fastboot-singleboot-layout.sh
    # shellcheck disable=SC1091
    source "$repo/src/image/fastboot-singleboot-layout.sh"
    seed_format=$(fastboot_signed_super_format /job/artifacts/super-boots/super-profiles.json)
fi
fedora_key=$repo/configs/keys/fedora-46.asc
[[ $(gpg --show-keys --with-colons "$fedora_key" | awk -F: '$1=="fpr"{print $10;exit}') == D924B10D3E810DABDD8B56B596E7E91491211FCE ]]
mkdir "$work/repos" "$work/keydb-fedora"
rpmkeys --dbpath "$work/keydb-fedora" --import "$fedora_key"
fedora_repository=https://dl.fedoraproject.org/pub/fedora/linux/development/rawhide/Everything/aarch64/os/
uke_repository=https://download.copr.fedorainfracloud.org/results/mcc45tr/uke-linux-dev/fedora-rawhide-aarch64/
if [[ $installed_root_profile == linux && -n ${UKE_COPR_ROOT_INPUTS:-} ]]; then
    # repository-kernel.sh has already validated the SDK marker and input path.
    fedora_repository=file:///inputs/target/rpms/fedora
    uke_repository=file:///inputs/target/rpms/uke
fi
cat > "$work/repos/rescue.repo" <<REPO
[rescue-fedora]
name=Original Fedora Rawhide rescue inputs
baseurl=$fedora_repository
enabled=1
gpgcheck=1
gpgkey=file://$fedora_key
skip_if_unavailable=False
REPO
root_keys=("$fedora_key")
recoveryctl_rpms=()
recoveryctl_record=null
if jq -e 'has("recoveryctl_rpm")' /job/request.json >/dev/null; then
    [[ $installed_root_profile == usb-console ]] || fail 'the recovery CLI is only used in the standalone USB profile'
    recoveryctl_record=$(jq -cer '
        .recoveryctl_rpm | select(keys == ["evr","sha256"]) |
        select(.evr | test("^[1-9][0-9]*[.][0-9]+[.][0-9]+-1[.]fc46$")) |
        select(.sha256 | test("^[0-9a-f]{64}$"))
    ' /job/request.json)
    recoveryctl_evr=$(jq -er .evr <<< "$recoveryctl_record")
    recoveryctl_sha=$(jq -er .sha256 <<< "$recoveryctl_record")
    recoveryctl_rpm=/job/uke-recoveryctl.rpm
    [[ -f $recoveryctl_rpm && ! -L $recoveryctl_rpm ]]
    printf '%s  %s\n' "$recoveryctl_sha" "$recoveryctl_rpm" | sha256sum -c --strict --quiet
    recoveryctl_metadata=$(rpm -qp --qf '%{EPOCHNUM} %{NAME} %{VERSION}-%{RELEASE} %{ARCH}' "$recoveryctl_rpm")
    [[ $recoveryctl_metadata == "0 uke-recoveryctl $recoveryctl_evr aarch64" ]]
    rpmkeys --dbpath /job/kernel-keydb --checksig "$recoveryctl_rpm" | grep -F 'signatures OK' >/dev/null
    recoveryctl_rpms+=("$recoveryctl_rpm")
fi
if [[ $installed_root_profile == linux ]]; then
    uke_key=/cache/uke-linux-dev.asc
    root_keys+=("$uke_key")
    cat >> "$work/repos/rescue.repo" <<REPO
[rescue-uke]
name=Signed Uke firmware for standalone Fedora rescue
baseurl=$uke_repository
enabled=1
gpgcheck=1
gpgkey=file://$uke_key
includepkgs=uke-firmware-303040
skip_if_unavailable=False
REPO
fi
packages=()
mapfile -t packages < <(jq -er '.packages[]' "$policy")
if [[ $recoveryctl_record != null ]]; then
    packages+=(f2fs-tools)
    root_keys+=("/cache/${kernel_repo#mcc45tr/}.asc")
    kernel_rpms+=("${recoveryctl_rpms[@]}")
fi
dnf=(dnf5 --use-host-config --installroot="$root" --releasever=rawhide
    --setopt="reposdir=$work/repos" --setopt="cachedir=$work/cache" --setopt=keepcache=True
    --setopt=install_weak_deps=False --setopt=tsflags=nodocs --setopt=installonly_limit=0
    --setopt=optional_metadata_types=filelists --setopt=max_parallel_downloads=3
    --setopt=gpgcheck=True --setopt=localpkg_gpgcheck=True
    --setopt='excludepkgs=python*,pypy*,*-debuginfo,*-debugsource,kernel,kernel-core,kernel-modules*')
if [[ $installed_root_profile == linux && ${UKE_OFFLINE:-0} == 1 && -z ${UKE_COPR_ROOT_INPUTS:-} ]]; then
    dnf+=(--cacheonly)
fi
"${dnf[@]}" -y install --downloadonly "${kernel_rpms[@]}" "${packages[@]}" > "$work/download.log" 2>&1
# Freeze, independently verify and budget the entire solved closure before any
# RPM scriptlet executes in the new root. No repository drift during replay.
find "$work/cache" -type f -name '*.rpm' -print0 > "$work/rpms.list"
rpms=("${kernel_rpms[@]}")
while IFS= read -r -d '' rpm_file; do rpms+=("$rpm_file"); done < "$work/rpms.list"
(( ${#rpms[@]} >= ${#packages[@]} && ${#rpms[@]} <= 256 )) || fail 'unexpected closure size'
installed_bytes=0
: > "$out/packages.tsv"
if [[ $installed_root_profile == linux ]]; then
    : > "$out/debugger-omissions.tsv"
fi
declare -A seen_packages=()
for archive in "${rpms[@]}"; do
    [[ -f $archive && ! -L $archive ]]
    IFS=$'\t' read -r arch size nevra name vendor < <(rpm -qp --qf $'%{ARCH}\t%{SIZE}\t%{NEVRA}\t%{NAME}\t%{VENDOR}\n' "$archive")
    [[ $arch == aarch64 || $arch == noarch ]]
    [[ $size =~ ^[0-9]+$ ]]
    installed_bytes=$((installed_bytes + size))
    keydb=$work/keydb-fedora
    if [[ $installed_root_profile == linux ]]; then
        [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && ! ${seen_packages[$name]+seen} ]] ||
            fail 'duplicate or invalid rescue RPM name'
        seen_packages[$name]=1
    fi
    if [[ $installed_root_profile == linux && $archive == "$core" ]]; then
        [[ $name == "$family-core" && $nevra == "$family-core-$evr.aarch64" ]] ||
            fail 'kernel package differs from the verified cohort'
        keydb=/job/kernel-keydb
    elif [[ $recoveryctl_record != null && $archive == "$recoveryctl_rpm" && $name == uke-recoveryctl ]]; then
        printf "%s  %s\n" "$recoveryctl_sha" "$archive" | sha256sum -c --strict --quiet
        keydb=/job/kernel-keydb
    elif [[ $installed_root_profile == linux && $name == uke-firmware-303040 ]]; then
        keydb=/job/kernel-keydb
    else
        [[ $vendor == 'Fedora Project' ]] || fail 'non-Fedora userspace'
        if [[ $installed_root_profile == linux ]]; then
            case $name in
                python*|pypy*|kernel|kernel-core|kernel-modules*|uke-*|senemos-uke-*) fail 'forbidden rescue provider' ;;
            esac
        fi
    fi
    rpmkeys --dbpath "$keydb" --checksig "$archive" | grep -F 'signatures OK' >/dev/null
    rpm -qpl "$archive" > "$work/files.list"
    if grep -E '(^|/)(python[0-9.]*|pypy[^/]*|libpython[^/]*)(/|$)|[.](py|pyc|pyo|pyz)$' "$work/files.list" > "$work/python-files"; then
        [[ $recoveryctl_record != null && $name == libstdc++ && ! -e $work/omit-gcc-debugger-files ]] ||
            fail 'Python file in rescue closure'
        debugger_paths='^(/usr/share/gcc-[0-9]+/python(/libstdcxx(/[A-Za-z0-9_.-]+)*)?|/usr/share/gdb/auto-load/usr/lib64/(libstdc[+][+][.]so[.][0-9.]+-gdb[.]py|__pycache__/libstdc[+][+][.]so[.][0-9.]+-gdb[.]cpython-[0-9]+([.]opt-[0-9]+)?[.]pyc))$'
        if grep -Ev "$debugger_paths" "$work/python-files" || grep -E '(^|/)[.]{1,2}(/|$)' "$work/python-files"; then
            fail 'unexpected Python file outside the Fedora C++ debugger helpers'
        fi
        sort -ru "$work/python-files" > "$work/omit-gcc-debugger-files"
    fi
    printf '%s\t%s\t%s\n' "$nevra" "$(sha256sum "$archive" | cut -d ' ' -f1)" "$size" >> "$out/packages.tsv"
done
((installed_bytes <= 1024*1024*1024)) || fail 'rescue RPM closure exceeds1GiB'
(( $(df -Pk /job | awk 'NR==2{print $4}') >= (installed_bytes*3+2147483648+1023)/1024 )) || fail 'closure exceeds the remaining storage budget'
rpm --root "$root" --initdb
rpm --root "$root" --import "${root_keys[@]}"
# A fresh proc belongs to this container PID namespace, read-only. No host /dev,
# physical disk, userdata or firmware partition is made available to scriptlets.
mount -t proc -o ro,nosuid,nodev,noexec proc "$root/proc"
mounted=true
# Passed by name to the shared transaction helper.
# shellcheck disable=SC2034
offline_dnf=("${dnf[@]}" --disable-repo='*')
# shellcheck source=../public/root-transaction.sh
# shellcheck disable=SC1091
source "$repo/src/public/root-transaction.sh"
# All resolved local RPMs are exact inputs; the explicit selection remains the
# reviewed package goals, resolved against those local inputs with no repositories.
# shellcheck disable=SC2034
selection=("${packages[@]}")
public_root_transaction "$root" "$work/install.log" offline_dnf rpms selection
umount "$root/proc"
mounted=false
rescue_config=("$root" "${console_args[@]}")
if [[ $installed_root_profile == linux ]]; then
    rescue_omit_debugger_files "$root" "$out/debugger-omissions.tsv" ||
        fail 'C++ debugger helper differs from its signed RPM file digest'
    cmp "$root/usr/share/senemos/uke/$release/source-commit" <(printf '%s\n' "$expected_source")
else
    # The immutable Fastboot rescue needs its signed module payload and
    # original Fedora kmod only.
    install -d -m755 "$root/usr/lib/modules"
    cp -a "$work/kernel/$modules" "$root/usr/lib/modules/"
    install -d -m755 "$root/usr/share/senemos/uke/$release"
    printf "%s\n" "$expected_source" > "$root/usr/share/senemos/uke/$release/source-commit"
    chmod 644 "$root/usr/share/senemos/uke/$release/source-commit"
fi
modprobe --show-depends -d "$root" -S "$release" g_serial > "$out/rescue-usb-module-closure.txt"
grep -Eq '/g_serial[.]ko([.]zst)?[[:space:]]*$' "$out/rescue-usb-module-closure.txt"
if [[ -f $work/omit-gcc-debugger-files ]]; then
    while IFS= read -r path; do
        installed=$root$path
        [[ $(realpath -m -- "$installed") == "$installed" ]]
        if [[ -d $installed ]]; then
            rmdir -- "$installed"
        elif [[ -e $installed ]]; then
            unlink -- "$installed"
        fi
    done < "$work/omit-gcc-debugger-files"
    cp -- "$work/omit-gcc-debugger-files" "$out/omitted-debugger-files.txt"
fi
bash "$repo/src/image/configure-fedora-rescue.sh" "${rescue_config[@]}"
[[ -x $root/usr/libexec/uke-rescue/console-login &&
   -f $root/usr/libexec/uke-rescue/rescue-admin-policy.sh &&
   -f $root/usr/libexec/uke-rescue/select-uke-userdata.sh ]]
# Documentation is deliberately omitted; required units and executable paths
# remain a strict recursive admission check.
systemd-analyze --root="$root" --man=no --recursive-errors=yes verify "${console_units[@]}" > "$out/units-audit.txt" 2>&1
bash "$repo/src/audit/check-target-payload.sh" "$root" > "$out/python-audit.txt"
[[ $(find "$root/usr/lib/modules" -mindepth 1 -maxdepth 1 -printf '%f\n') == "$release" ]]
(cd "$root/usr/lib/modules/$release"; sha256sum -c "/job/artifacts/kernel/payload.sha256") > "$out/kernel-payload-audit.txt"
rpm --root "$root" -qa --qf $'%{NEVRA}\n' | LC_ALL=C sort > "$out/installed-nevras.txt"
cut -f1 "$out/packages.tsv" | LC_ALL=C sort -u > "$work/expected-nevras"
grep -v '^gpg-pubkey-' "$out/installed-nevras.txt" > "$work/actual-nevras"
cmp "$work/expected-nevras" "$work/actual-nevras"
if [[ $recoveryctl_record != null ]]; then
    recoveryctl_path=/usr/bin/uke-recoveryctl
    [[ -f $root$recoveryctl_path && -x $root$recoveryctl_path && ! -L $root$recoveryctl_path ]]
    readelf -hW "$root$recoveryctl_path" | grep -Eq '^[[:space:]]*Machine:[[:space:]]+AArch64$'
    modprobe --dirname "$root" --set-version "$release" --show-depends libcomposite > "$out/recoveryctl-usb-observation.txt"
    recoveryctl_payload_sha=$(rpm -qp --qf '[%{FILENAMES}\t%{FILEDIGESTS}\n]' "$recoveryctl_rpm" |
        awk -F '\t' -v path="$recoveryctl_path" '$1==path {print $2; ++matches} END {exit matches!=1}')
    [[ $recoveryctl_payload_sha =~ ^[a-f0-9]{64}$ ]]
    printf '%s  %s\n' "$recoveryctl_payload_sha" "$root$recoveryctl_path" | sha256sum -c --strict --quiet
    f2fs_tools=(/usr/bin/mkfs.f2fs /usr/bin/fsck.f2fs)
    rpm --root "$root" -q --qf '[%{FILENAMES}\t%{FILEDIGESTS}\n]' f2fs-tools > "$work/f2fs-tool-digests"
    for path in "${f2fs_tools[@]}"; do
        [[ -f $root$path && -x $root$path && ! -L $root$path ]]
        readelf -hW "$root$path" | grep -Eq '^[[:space:]]*Machine:[[:space:]]+AArch64$'
        digest=$(awk -F '\t' -v path="$path" '$1==path {print $2; ++matches} END {exit matches!=1}' "$work/f2fs-tool-digests")
        [[ $digest =~ ^[a-f0-9]{64}$ ]]
        printf '%s  %s\n' "$digest" "$root$path" | sha256sum -c --strict --quiet
    done
fi
# Remove only this fresh root's assembly cache/logs; keep normal RPM ownership.
for path in "$root/var/cache" "$root/var/log"; do find "$path" -mindepth 1 -depth -delete; done
used=$(du -sb "$root" | awk '{print $1}')
image_mib=$((((used + used/4 + 100663296 + 1048575) / 1048576 + 63) / 64 * 64))
minimum=$(jq -er .minimum_image_mib "$policy")
maximum=$(jq -er .maximum_image_mib "$policy")
((image_mib >= minimum)) || image_mib=$minimum
((image_mib <= maximum)) || fail 'populated rescue exceeds its bounded image policy'
# This immutable public record survives filesystem growth and interrupted
# metadata transitions. It grants no repair, key or resume authority.
if [[ $installed_root_profile == userdata ]]; then
    minimum_super=4294967296
    if [[ $seed_format == esp ]]; then minimum_super=$(fastboot_esp_seed_bytes); fi
    bash "$repo/src/image/rescue-seed-manifest.sh" "$root" "$((image_mib*1048576))" "$info" "$minimum_super" "$seed_format"
fi
image=$out/rescue.ext4
chmod 0755 "$root"
truncate -s "${image_mib}M" "$image"
mke2fs -q -F -t ext4 -b4096 -m1 -L FEDORA_RESCUE \
    -E root_owner=0:0,root_perms=0755,lazy_itable_init=0,lazy_journal_init=0 -d "$root" "$image"
contexts=$root/etc/selinux/targeted/contexts/files/file_contexts
"$UKE_IMAGE_TOOLS/ext4-labels" apply "$image" "$root" "$contexts"
"$UKE_IMAGE_TOOLS/ext4-labels" verify "$image" "$root" "$contexts" > "$out/selinux-audit.txt"
e2fsck -fn "$image" > "$out/filesystem-audit.txt" 2>&1
debugfs -R "dump /etc/fstab $work/readback-fstab" "$image" >/dev/null 2>&1
cmp "$root/etc/fstab" "$work/readback-fstab"
if [[ $installed_root_profile == userdata ]]; then
    debugfs -R "dump /usr/share/uke-rescue/seed-layout.json $work/readback-seed-layout.json" "$image" >/dev/null 2>&1
    cmp "$root/usr/share/uke-rescue/seed-layout.json" "$work/readback-seed-layout.json"
fi
debugfs -R "dump /usr/lib/systemd/systemd $work/readback-systemd" "$image" >/dev/null 2>&1
cmp "$root/usr/lib/systemd/systemd" "$work/readback-systemd"
if [[ $recoveryctl_record != null ]]; then
    debugfs -R "dump $recoveryctl_path $work/readback-recoveryctl" "$image" >/dev/null 2>&1
    cmp "$root$recoveryctl_path" "$work/readback-recoveryctl"
    for path in "${f2fs_tools[@]}"; do
        debugfs -R "dump $path $work/readback-${path##*/}" "$image" >/dev/null 2>&1
        cmp "$root$path" "$work/readback-${path##*/}"
    done
    debugfs -R "dump /etc/modules-load.d/40-uke-usb-observation.conf $work/readback-usb-observation" "$image" >/dev/null 2>&1
    printf 'libcomposite\n' | cmp - "$work/readback-usb-observation"
fi
cp "$info" "$out/kernel-info.json"
sha256sum "$repo/src/image/"{compose-fedora-rescue,configure-fedora-rescue,rescue-seed-manifest,fastboot-singleboot-layout,compose-signed-super-boots}.sh \
    "$repo/src/image/"{rescue-console-login,rescue-admin-policy,select-uke-userdata}.sh \
    "$repo/src/image/"uke-rescue-{usb,console}.service "$repo/src/image/"40-uke-{rescue-serial,usb-console}.conf \
    "$repo/scripts/verify-rescue-console.sh" \
    "$repo/src/public/"{repository-tools,repository-kernel,cohort,root-transaction}.sh \
    "$repo/src/audit/check-target-payload.sh" "$policy" > "$out/source-sha256.txt"
if [[ $installed_root_profile == linux ]]; then
    sha256sum "$repo/src/image/rescue-debugger-files.sh" >> "$out/source-sha256.txt"
fi
jq -n --slurpfile kernel "$info" --argjson bytes "$((image_mib*1048576))" --arg hash "$(sha256sum "$image" | cut -d ' ' -f1)" \
    --argjson installed "$installed_bytes" --argjson packages "${#rpms[@]}" --arg installed_root_profile "$installed_root_profile" \
    --arg seed_format "$seed_format" --argjson recoveryctl_rpm "$recoveryctl_record" \
    '{schema_version:1,artifact_kind:"unqualified-fedora-rescue-root",architecture:"aarch64",filesystem:"ext4",
      label:"FEDORA_RESCUE",raw_bytes:$bytes,sha256:$hash,kernel:$kernel[0],rpm_count:$packages,
      seed_layout_format:$seed_format,installed_rpm_bytes:$installed,$installed_root_profile,original_fedora_userspace:true,signatures_verified:true,
      python_payload_audited:true,matching_kernel_payload_verified:true,ext4_readback_verified:true,
      selinux_labels_verified:true,root_read_only:true,userdata_automount:false,network_enabled:false,
      root_password_locked:true,automatic_repair:false,source_compiled_here:false,
      firmware_or_gpt_written:false,operating_system_boot_tested:false,physical_ufs_tested:false,
      secure_boot_qualified:false,encryption_qualified:false} |
      if $recoveryctl_rpm == null then . else . + {$recoveryctl_rpm} end' > "$out/rescue-composition.json"
bash "$repo/scripts/verify-rescue-console.sh" "$image" "$out/rescue-composition.json" "$out/rescue-console-readback.json"
printf 'Original Fedora rescue filesystem composed; protected boot, authenticated repair and physical acceptance remain open.\n'

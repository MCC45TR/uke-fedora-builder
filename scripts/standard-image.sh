#!/usr/bin/env bash
# Keep the standard Fedora core immutable. Compose the Mobile identity independently.
set -Eeuo pipefail
root=$(git rev-parse --show-toplevel)
tree=$root/uke-fedora-builder
source "$tree/src/public/profile.sh"
image_profile "$IMAGE_RELEASE" "$IMAGE_DESKTOP" "${IMAGE_SHELL:-bash}" ext4 "$IMAGE_BOOT" "$IMAGE_CHANNEL"
[[ -z $PROFILE_BLOCK && $PROFILE_BOOT != sbab ]]
export UKE_CONTAINER_ENGINE=docker
if [[ $PROFILE_DESKTOP == kde-mobile ]]; then
    # Fedora Mobile requires its own release identity, incompatible with the basic core.
    [[ $PROFILE_CHANNEL == dev && $PROFILE_BOOT == singb ]]
    [[ -n ${UKE_MOBILE_TEST_HASH:-} ]] || { echo "Missing temporary Mobile test account input" >&2; exit 1; }
    CORE_SHA=''
else
    [[ $CORE_SHA =~ ^[0-9a-f]{64}$ ]]
    archive=$RUNNER_TEMP/shared/core.tar.zst
    printf '%s  %s\n' "$CORE_SHA" "$archive" | sha256sum --check --strict
    export UKE_SHARED_CORE_PHASE=import UKE_SHARED_CORE_INPUT=$archive
fi
out=$RUNNER_TEMP/desktop
"$root/ukelinux.sh" --build image --mode "$PROFILE_MODE" --filesystem ext4 --shell "$PROFILE_SHELL" \
    --desktop "$PROFILE_DESKTOP" --release "$IMAGE_RELEASE" --channel "$PROFILE_CHANNEL" \
    --kernel-rpm "$IMAGE_KERNEL_RPM" --linux-size 8192 --out "$out" --yes
dirs=("$out"/image-*/artifacts)
[[ ${#dirs[@]} == 1 && -s ${dirs[0]}/manifest.json ]]
(cd "${dirs[0]}"; sha256sum --check --quiet --strict SHA256SUMS)
read -r abi evr commit kernel_profile < <(jq -er --arg sha "$CORE_SHA" --arg channel "$PROFILE_CHANNEL" '
    select((.shared_core_sha256 // "")==$sha and .channel==$channel and .kernel_rpm_signature=="verified COPR signature") |
    [.kernel_release, (.rpm_version_release+.rpm_dist), .kernel_source_commit,.kernel_profile] | @tsv' "${dirs[0]}/manifest.json")
base=$(jq -er --arg target "$IMAGE_RELEASE" '.fedora_targets[$target].images.aarch64' "$tree/configs/build-rules.json")
[[ $base =~ ^registry[.]fedoraproject[.]org/fedora@sha256:[a-f0-9]{64}$ ]]
job=$RUNNER_TEMP/package
mkdir -p "$job"/{artifacts,cache}
mounts=(-v "$tree:/builder:ro" -v "$job:/job" -v "${dirs[0]}:/desktop:ro")
export DESKTOP_BUILDER
DESKTOP_BUILDER=$(git -C "$tree" rev-parse HEAD)
if [[ $PROFILE_BOOT == singb ]]; then
    jq -n --arg evr "$evr" --arg source "$commit" --arg release "$abi" --arg channel "$PROFILE_CHANNEL" --arg profile "$kernel_profile" \
        '{channel:$channel,fedora_release:"rawhide",kernel_profile:$profile,kernel_rpm_request:$evr,
          expected_kernel_release:$release,expected_kernel_source:$source}' > "$job/request.json"
    docker run --rm --cpus=2 --memory=3g --pids-limit=512 --cap-add=SYS_ADMIN --security-opt apparmor=unconfined \
        "${mounts[@]}" -v "$job/cache:/cache" "$base" bash -Eeuo pipefail -c '
        dnf5 -y --setopt=install_weak_deps=False install jq gnupg2 curl cpio e2fsprogs util-linux coreutils findutils diffutils grep sed gawk binutils systemd systemd-libs libselinux libstdc++ kmod android-tools dosfstools dnf5-plugins
        : > /.uke-rescue-worker
        bash /builder/src/image/compose-fedora-rescue.sh
        minimum=4294967296
        if [[ $(jq -er .seed_layout_format /job/artifacts/rescue/rescue-composition.json) == esp ]]; then
            source /builder/src/image/fastboot-singleboot-layout.sh
            minimum=$(fastboot_esp_seed_bytes)
        fi
        bash /builder/src/image/compose-fastboot-super-seed.sh /job/artifacts/rescue "$minimum" /job/artifacts/super-seed
        cd /job/artifacts/super-boots
        files=(boot.img rescue-boot.img super-profiles.json)
        if [[ -f shared-kernel-manifest.json ]]; then files+=(shared-kernel-manifest.json); fi
        sha256sum "${files[@]}" > SHA256SUMS'
fi
docker run --rm "${mounts[@]}" -e DESKTOP_BUILDER -e PROFILE_BOOT="$PROFILE_BOOT" -e PROFILE_CHANNEL="$PROFILE_CHANNEL" "$base" bash -Eeuo pipefail -c '
    packages=(android-tools e2fsprogs dosfstools util-linux jq zip unzip socat diffutils findutils grep tzdata)
    if [[ $PROFILE_BOOT == multib ]]; then packages+=(systemd-ukify systemd-boot-unsigned-aa64 systemd-tools sbsigntools openssl mtools); fi
    if [[ $PROFILE_BOOT == singb && $PROFILE_CHANNEL == dev ]]; then
        packages+=(curl cpio)
        export UKE_BUNDLE_FASTBOOT=1
    fi
    dnf5 -y --setopt=install_weak_deps=False install "${packages[@]}"
    if [[ $PROFILE_BOOT == singb ]]; then
        bash /builder/src/image/package-rawhide-fastboot.sh /desktop /job/artifacts /job/final "$@"
    else
        bash /builder/src/image/package-multiboot.sh /desktop /job/final
    fi' bash "$abi" "$evr" "$commit" "$PROFILE_CHANNEL" "$PROFILE_SESSION"
sudo chown -R "$(id -u):$(id -g)" "$job/final"
printf 'directory=%s\n' "$job/final" >> "$GITHUB_OUTPUT"

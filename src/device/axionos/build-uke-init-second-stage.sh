#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build AxionOS platform artifacts in a dedicated native ARM64 checkout.
set -Eeuo pipefail
export LC_ALL=C
umask 077

[[ ( $# == 5 || ( $# == 6 && $6 == --graphics-only ) ) && -d $1 && -d $2 && -d $3 &&
   ! -e $4 && ! -L $4 && ! -e $5 && ! -L $5 ]] || {
    printf 'Usage: %s AXION_CHECKOUT SUPPLEMENTAL_GIT_REPOS JAVA_INPUTS NEW_BUILD_ROOT NEW_OUTPUT [--graphics-only]\n' "${0##*/}" >&2
    exit 64
}
[[ $(uname -s) == Linux && $(uname -m) == aarch64 ]] || {
    printf 'The AxionOS init producer requires a Linux ARM64 build worker\n' >&2
    exit 1
}

checkout=$(realpath -e -- "$1")
repositories=$(realpath -e -- "$2")
java_inputs=$(realpath -e -- "$3")
build_root=$(realpath -m -- "$4")
output=$(realpath -m -- "$5")
[[ $checkout != / && $build_root != "$checkout" && $build_root != "$checkout/"* &&
   $output != "$checkout" && $output != "$checkout/"* && $output != "$build_root" &&
   $output != "$build_root/"* && -d ${build_root%/*} && -d ${output%/*} ]]
[[ -d $checkout/.repo && ! -L $checkout/.repo ]]
exec {checkout_lock}>"$checkout/.repo/uke-init-build.lock"
flock --nonblock "$checkout_lock"

here=$(cd -- "$(dirname -- "$0")" && pwd)
profile=$here/uke-2.9-20261123
manifest=$profile/init-platform-lock.xml
manifest_hash=$(jq -er '.platform_manifest_sha256' "$profile/init-source.json")
host_lock=$profile/init-native-host-lock.json
mkdir -- "$build_root" "$build_root/home"
bash "$here/verify-uke-init-platform.sh" "$checkout" "$manifest" "$manifest_hash" "$build_root/resolved-manifest.xml"

jq -c '.locked_platform_toolchains[]' "$host_lock" > "$build_root/platform-toolchains.jsonl"
while IFS= read -r row; do
    project=$(jq -er '.project_path' <<< "$row")
    revision=$(jq -er '.commit' <<< "$row")
    path=$(jq -er '.source_path' <<< "$row")
    [[ $(git -C "$checkout/$project" rev-parse HEAD) == "$revision" ]]
    if [[ $path == . ]]; then
        git_tree="$revision^{tree}"
    else
        git_tree="$revision:$path"
    fi
    [[ $(git -C "$checkout/$project" rev-parse --verify "$git_tree") == "$(jq -er '.tree_oid' <<< "$row")" ]]
done < "$build_root/platform-toolchains.jsonl"

bash "$here/stage-uke-java8-classpath.sh" "$checkout/prebuilts/jdk/jdk8"

tools=$build_root/native-tools
bash "$here/stage-uke-init-host-tools.sh" "$host_lock" "$repositories" "$java_inputs" "$tools"
bash "$here/prepare-uke-init-host-arm64.sh" "$checkout" "$build_root/host-patch"
if [[ ${6:-} == --graphics-only ]]; then
    bash "$here/prepare-uke-graphics-source.sh" "$checkout/build/make" \
        "$checkout/external/drm_hwcomposer" "$build_root/graphics-product"
else
    bash "$here/prepare-uke-init-source.sh" "$checkout/system/core" "$build_root/init-patch"
fi

jq -er '.supplemental_toolchains[].destination, .worker_java.destination' "$host_lock" > "$build_root/tool-destinations"
while IFS= read -r destination; do
    [[ -d $tools/$destination && ! -e $checkout/$destination && ! -L $checkout/$destination ]]
done < "$build_root/tool-destinations"
while IFS= read -r destination; do
    mkdir -p -- "$checkout/${destination%/*}"
    mv -T --no-clobber -- "$tools/$destination" "$checkout/$destination"
    [[ ! -e $tools/$destination ]]
done < "$build_root/tool-destinations"
(
    cd -- "$build_root/host-patch"
    sha256sum --check --strict SHA256SUMS
)
while IFS=$'\t' read -r before after file; do
    cp --preserve=mode -- "$build_root/host-patch/$file" "$checkout/$file"
done < "$profile/init-arm64-host.tsv"
if [[ ${6:-} == --graphics-only ]]; then
    cp --preserve=mode -- "$build_root/graphics-product/aosp_arm64.mk" "$checkout/build/make/target/product/aosp_arm64.mk"
    cp --preserve=mode -- "$build_root/graphics-product/ResourceManager.cpp" "$checkout/external/drm_hwcomposer/drm/ResourceManager.cpp"
else
    for file in Android.bp property_service.cpp; do
        cp --preserve=mode -- "$build_root/init-patch/init/$file" "$checkout/system/core/init/$file"
    done
fi

product=$(jq -er '.target.product' "$host_lock")
release=$(jq -er '.target.release' "$host_lock")
variant=$(jq -er '.target.variant' "$host_lock")
module=$(jq -er '.target.module' "$host_lock")
install_path=$(jq -er '.target.installed_path' "$host_lock")
java_path=$(jq -er '.worker_java.destination' "$host_lock")
jq -er '.environment | to_entries[] | "\(.key)=\(.value)"' "$host_lock" > "$build_root/build-environment"
mapfile -t tool_environment < "$build_root/build-environment"
jobs=$(nproc)
if ((jobs > 8)); then jobs=8; fi
build_environment=(
    env -i PATH=/usr/bin:/bin HOME="$build_root/home" LC_ALL=C TZ=UTC
    OUT_DIR="$build_root/out" TARGET_PRODUCT="$product" TARGET_RELEASE="$release"
    TARGET_BUILD_VARIANT="$variant" TARGET_BUILD_TYPE=release
    OVERRIDE_ANDROID_JAVA_HOME="$checkout/$java_path"
    GIT_ALLOW_PROTOCOL= GIT_NO_LAZY_FETCH=1
    UKE_SOONG_COPR_PROC="${UKE_SOONG_COPR_PROC:-0}"
    "${tool_environment[@]}"
)

# Use the same Soong entry point as Android make. Axion's interactive lunch
# also invokes roomservice, which can resolve projects outside the manifest.
cd -- "$checkout"
run_soong() {
    local log=$1
    shift
    "${build_environment[@]}" bash build/soong/soong_ui.bash "$@" 2>&1 | tee "$log"
    if grep -Fiq 'Build sandboxing disabled due to nsjail error.' "$log"; then
        printf 'The native Soong build requires its ARM64 sandbox\n' >&2
        return 1
    fi
}
run_graph_config() {
    local required
    local variables="$build_root/out/soong/soong.$product.variables"
    required=$(grep -oE '\$\([A-Z][A-Z0-9_]*\)' vendor/lineage/build/soong/Android.bp |
        sed -e 's/^\$(//' -e 's/)$//' | sort -u | jq -Rnc '[inputs]')
    # The configuration-only mode leaves Ninja enabled unless explicitly skipped.
    run_soong "$build_root/graph-config.log" --make-mode --config-only --skip-ninja
    if [[ ! -s $variables ]]; then
        printf 'Soong did not write product configuration to %s\n' "$variables" >&2
        return 1
    fi
    jq -e --arg product "$product" --argjson required "$required" '
        .VendorVars.lineageVarsPlugin as $exports |
        .DeviceProduct == $product and .DeviceArch == "arm64" and .Debuggable == false and
        ($required | index("TARGET_KERNEL_PLATFORM_TARGET") != null) and
        all($required[]; . as $name | ($exports[$name] | type) == "string")
    ' "$variables" >/dev/null || {
        printf 'The AxionOS generic product did not export the Lineage generator variables\n' >&2
        return 1
    }
    printf 'AxionOS product configuration exports all Lineage generator variables\n'
    if [[ $1 == --graphics-only ]]; then
        jq -e '.VendorVars.minigbm.platform == "msm"' "$build_root/out/soong/soong.variables" >/dev/null || {
            printf 'The AxionOS graphics product did not select the MSM minigbm backend\n' >&2
            return 1
        }
    fi
}
run_soong_graph() (
    run_soong "$build_root/graph.log" --make-mode -j"$jobs" nothing &
    graph=$!
    bash "$here/observe-soong-graph.sh" "$graph" "$build_root/out/host/linux-arm64/bin/soong_build" 120 &
    observer=$!
    trap 'kill "$observer" 2>/dev/null || true; wait "$observer" 2>/dev/null || true' EXIT
    wait "$graph"
)
run_graph_config "${6:-}"
run_soong_graph
if [[ ${6:-} == --graphics-only ]]; then
    modules=(android.hardware.composer.hwc3-service.drm android.hardware.graphics.allocator-service.minigbm
             drm_hwcomposer_atom_reporter libminigbm_gralloc libminigbm_gralloc4_utils mapper.minigbm gralloc.minigbm)
    run_soong "$build_root/graphics.log" --make-mode -j"$jobs" "${modules[@]}"
else
    notice_module=uke_axion_init_notice
    run_soong "$build_root/init.log" --make-mode -j"$jobs" "$module" "$notice_module"
fi
"${build_environment[@]}" bash build/soong/soong_ui.bash --dumpvar-mode --abs PRODUCT_OUT \
    > "$build_root/product-out" 2> "$build_root/product-out.log"
product_out=$(<"$build_root/product-out")
[[ $product_out == "$build_root/out/"* && -d $product_out && $(realpath -e -- "$product_out") == "$product_out" ]]
if [[ ${6:-} == --graphics-only ]]; then
    bash "$here/collect-uke-graphics-build.sh" "$checkout" "$product_out" "$build_root/resolved-manifest.xml" \
        "$build_root/graphics-product" "$output"
    exit 0
fi
[[ $(realpath -e -- "$product_out/$install_path") == "$product_out/$install_path" ]]
notice_dir=$build_root/out/soong/.intermediates/system/core/init/$notice_module
find "$notice_dir" -type f -name NOTICE.axion-init -print0 > "$build_root/notice-outputs"
mapfile -d '' -t notices < "$build_root/notice-outputs"
[[ ${#notices[@]} == 1 && -s ${notices[0]} ]]
work=$(mktemp -d -- "${output%/*}/.axion-init-output.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
bash "$here/collect-uke-init-build.sh" "$checkout/system/core" "$build_root/resolved-manifest.xml" \
    "$product_out/$install_path" "$work/result"
install -m644 -- "${notices[0]}" "$work/result/NOTICE"
notice_hash=$(sha256sum < "$work/result/NOTICE")
jq --slurpfile native_host "$tools/init-native-host-inputs.json" --arg product "$product" \
    --arg release "$release" --arg variant "$variant" --arg notice_sha256 "${notice_hash%% *}" '
    . + {native_host:$native_host[0], build_product:{$product,$release,$variant}, $notice_sha256}
' "$work/result/init-build.json" > "$work/with-host.json"
mv -T -- "$work/with-host.json" "$work/result/init-build.json"
mv -T --no-clobber -- "$work/result" "$output"
[[ ! -e $work/result ]]

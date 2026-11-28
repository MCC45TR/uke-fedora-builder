#!/usr/bin/bash
# Pure command-line and service policy; no device or shell execution.
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=../src/image/early-super-policy.sh
# shellcheck disable=SC1091
source "$repo/src/image/early-super-policy.sh"
normal='root=PARTLABEL=userdata rw rootfstype=ext4,f2fs,xfs,btrfs panic=10'
rescue='root=/dev/mapper/uke-rescue ro rootfstype=ext4 senemos.role=rescue senemos.super=seed4-v1 noresume'
[[ $(uke_early_super_policy "$normal") == none ]]
[[ $(uke_early_super_policy "$normal senemos.super=seed4-v1") == userdata ]]
[[ $(uke_early_super_policy "$rescue") == rescue ]]
[[ $(uke_early_super_policy "$normal senemos.super=seed4-v1 resume=/dev/mapper/private-swap") == userdata ]]
reject() { if uke_early_super_policy "$1" >/dev/null 2>&1;then echo 'Unsafe early-super role accepted' >&2;exit 1;fi; }
for suffix in 'root=PARTLABEL=userdata' 'rootfstype=ext4' rw ro 'resume=/dev/mapper/uke-swap' resume_offset=1 noresume senemos.role=rescue senemos.super=seed4-v1;do
    reject "$rescue $suffix"
done
reject "${rescue/noresume/}"
reject "${rescue/ ro / rw }"
reject "${rescue/seed4-v1/seed5-v1}"
reject "${rescue/rootfstype=ext4/rootfstype=f2fs}"
reject "${rescue/ senemos.super=seed4-v1/}"
reject "$normal senemos.role=rescue"
reject "$normal senemos.super=seed5-v1"
reject "$normal senemos.super=seed4-v1 senemos.super=seed4-v1"
reject "$normal senemos.super=seed4-v1"$'\n'"$normal"
printf -v huge '%8193s' ''
reject "$huge"
grep -Fxq 'ConditionKernelCommandLine=senemos.super=seed4-v1' "$repo/src/image/dracut/96uke-super-boot/uke-super-prepare.service"
grep -Fxq "if [[ \$mode != rescue ]];then exec /usr/libexec/uke-root-guard;fi" "$repo/src/image/guard-early-rescue.sh"
echo 'Early-super pure policy: normal root delegated; exact opt-in/rescue accepted; duplicate, foreign, writable and resume rescue selectors refused. No device test.'

# Exercise the real role routing with inert actions and a private runtime.
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
mkdir "$work/bin"
cp "$repo/src/image/early-super-policy.sh" "$work/"
uid=$(id -u)
sed -e "s|< /proc/cmdline|< \"$work/cmdline\"|" \
    -e "s|runtime=/run/uke-super-early|runtime=$work/runtime|" \
    -e 's/$(id -u) == 0/$(id -u) == '"$uid"'/' \
    -e "s/== 0:700/== $uid:700/" \
    "$repo/src/image/prepare-early-super.sh" > "$work/prepare.sh"
export UKE_TEST_EVENTS="$work/events"
export PATH="$work/bin:$PATH"
cat > "$work/bin/udevadm" <<'STUB'
#!/usr/bin/bash
[[ $* == 'settle --timeout=40' ]]
STUB
chmod 755 "$work/bin/udevadm"
cat > "$work/select-uke-super.sh" <<'STUB'
uke_open_physical_super() { exec 3< /dev/null; }
STUB
cat > "$work/fastboot-singleboot-layout.sh" <<'STUB'
fastboot_super_layout() { printf 'seed\n' >> "$UKE_TEST_EVENTS"; echo '{}'; }
STUB
cat > "$work/provision-fastboot-super.sh" <<'STUB'
printf 'provision\n' >> "$UKE_TEST_EVENTS"
echo '{"all_metadata_views_ready":true,"userdata_modified":false,"gpt_modified":false}'
STUB
cat > "$work/map-fastboot-rescue.sh" <<'STUB'
printf 'map\n' >> "$UKE_TEST_EVENTS"
if [[ ${UKE_TEST_BAD_RESCUE:-0} == 1 ]]; then echo '{}'; exit; fi
echo '{"readonly_linear_mapping":true,"three_slot_topology_verified":true,"ext4_label_and_full_capacity_verified":true}'
STUB
printf '%s\n' "$rescue" > "$work/cmdline"
: > "$UKE_TEST_EVENTS"
bash "$work/prepare.sh" > "$work/ready"
grep -Fq UKE_EARLY_RESCUE_READY "$work/ready"
[[ $(<"$UKE_TEST_EVENTS") == map ]]
: > "$UKE_TEST_EVENTS"
if UKE_TEST_BAD_RESCUE=1 bash "$work/prepare.sh" > "$work/refused" 2>&1; then
    echo 'Incomplete rescue mapping was accepted' >&2
    exit 1
fi
[[ $(<"$UKE_TEST_EVENTS") == map ]]
grep -Fq 'UKE_EARLY_SUPER_REJECTED: rescue mapper did not verify' "$work/refused"
printf '%s\n' "$normal senemos.super=seed4-v1" > "$work/cmdline"
: > "$UKE_TEST_EVENTS"
bash "$work/prepare.sh" > "$work/normal"
grep -Fq UKE_EARLY_SUPER_READY "$work/normal"
[[ $(<"$UKE_TEST_EVENTS") == $'seed\nprovision' ]]
echo 'Existing and refused rescue mapping branches never call the userdata provisioner.'

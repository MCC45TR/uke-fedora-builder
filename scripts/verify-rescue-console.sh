#!/usr/bin/bash
# Read-only inspection of one public rescue file. No root, mount or device access.
set -Eeuo pipefail
export LC_ALL=C
umask 077
fail(){ printf 'UKE_RESCUE_READBACK_REJECTED: %s\n' "$*" >&2;exit 1; }
[[ $# == 3 || $# == 4 ]] || fail 'usage: verify-rescue-console.sh RESCUE_EXT4 COMPOSITION_JSON NEW_RECEIPT [SUPER_COMPOSITION_JSON]'
image=$(realpath "$1");composition=$(realpath "$2");receipt=$(realpath -m "$3")
[[ -f $image && ! -L $1 && -f $composition && ! -L $2 &&
   $(stat -c %s "$composition") -le 65536 &&
   ! -e $receipt && ! -L $3 && -d ${receipt%/*} ]] || fail 'regular inputs and new receipt required'
source_dir=$(cd -- "$(dirname -- "$0")/../src/image" && pwd)
jq -e '.artifact_kind=="unqualified-fedora-rescue-root" and .filesystem=="ext4" and
 .root_password_locked and .signatures_verified and .python_payload_audited and
 .ext4_readback_verified and .selinux_labels_verified and
 (.raw_bytes|type=="number" and .>=536870912 and .<=1073741824) and
 (.sha256|test("^[a-f0-9]{64}$"))' "$composition" >/dev/null || fail 'unqualified rescue composition input differs'
source_hash=$(jq -er .sha256 "$composition")
profile=$(jq -er 'if has("installed_root_profile") then .installed_root_profile else "userdata" end |
 select(. == "userdata" or . == "linux" or . == "usb-console")' "$composition") || fail 'invalid installed Fedora root profile'
expected_hash=$source_hash
expected_bytes=$(jq -er .raw_bytes "$composition")
super_hash=''
if [[ $# == 4 ]];then
 [[ $profile == userdata ]] || fail 'legacy expansion is unavailable for the dedicated Fedora root profile'
 [[ -f $4 && ! -L $4 && $(stat -c %s "$4") -le 65536 ]] || fail 'regular bounded super composition required'
 jq -e '.liblp_three_slot_readback and .independent_aosp_decode and .both_logical_payloads_byte_matched and
  .rescue_full_capacity and .layout.phase=="seed" and
  (.super_sparse_sha256|test("^[a-f0-9]{64}$")) and
  (.rescue_raw_sha256|test("^[a-f0-9]{64}$")) and
  (if .layout.schema_version==4 then .all_logical_payloads_byte_matched and
    .esp_fat32_readback_verified and (.esp_raw_sha256|test("^[a-f0-9]{64}$")) else true end)' "$4" >/dev/null ||
  fail 'missing native seed expansion/readback proof'
 # shellcheck source=../src/image/fastboot-singleboot-layout.sh
 # shellcheck disable=SC1091
 source "$source_dir/fastboot-singleboot-layout.sh"
 format=$(fastboot_super_format "$(jq -er .layout.schema_version "$4")")
 layout=$(fastboot_super_layout "$(jq -er .layout.super_bytes "$4")" seed "$format")
 [[ $(jq -Sc .layout "$4") == "$(jq -Sc . <<< "$layout")" ]] || fail 'expanded rescue layout differs from the exact seed policy'
 expected_hash=$(jq -er .rescue_raw_sha256 "$4")
 expected_bytes=$(jq -er '.layout.partitions[]|select(.role=="fedora-live-rescue")|.bytes' "$4")
 super_hash=$(jq -er .super_sparse_sha256 "$4")
 ((expected_bytes>=$(jq -er .raw_bytes "$composition"))) || fail 'expanded rescue is smaller than its source'
fi
hash=$(sha256sum "$image" | cut -d' ' -f1)
[[ $hash == "$expected_hash" && $(stat -c %s "$image") == "$expected_bytes" ]] || fail 'rescue file differs from the exact source or native expanded-payload receipt'
work=$(mktemp -d /tmp/uke-rescue-readback.XXXXXXXX)
trap 'find "$work" -depth -delete' EXIT
dump(){
 local path=$1 destination=$2 bytes
 debugfs -R "stat $path" "$image" > "$work/stat.txt" 2>&1
 grep -Eq 'Type: regular[[:space:]]+Mode:[[:space:]]+0?[0-7]{3}' "$work/stat.txt" || fail "not a regular rescue file: $path"
 grep -Eq '^User:[[:space:]]+0[[:space:]]+Group:[[:space:]]+0[[:space:]]' "$work/stat.txt" || fail "foreign-owned rescue file: $path"
 bytes=$(awk '/^User:/{for(i=1;i<NF;i++)if($i=="Size:"){n++;value=$(i+1)}}END{if(n!=1)exit 1;print value}' "$work/stat.txt")
 [[ $bytes =~ ^[0-9]+$ && $bytes -le 1048576 ]] || fail "oversized rescue file: $path"
 debugfs -R "dump $path $destination" "$image" > "$work/debugfs.log" 2>&1 || fail 'cannot read rescue filesystem'
 [[ -f $destination && ! -L $destination && $(stat -c %s "$destination") -le 1048576 ]] || fail "missing or oversized rescue file: $path"
}
absent(){
 debugfs -R "stat $1" "$image" > "$work/stat.txt" 2>&1
 sed 's/[[:space:]]*$//' "$work/stat.txt" | grep -Fxq "$1: File not found by ext2_lookup" ||
  fail "unexpected rescue file: $1"
}
: > "$work/files.jsonl"
marker=/usr/libexec/uke-rescue/credential-source
if [[ $profile != userdata ]]; then
 dump "$marker" "$work/profile"
 grep -Eq 'Type: regular[[:space:]]+Mode:[[:space:]]+0?444([[:space:]]|$)' "$work/stat.txt" || fail 'credential source mode differs'
 grep -Eq 'Links:[[:space:]]+1[[:space:]]' "$work/stat.txt" || fail 'credential source link count differs'
 cmp -s "$work/profile" <(printf '%s\n' "$profile") || fail 'credential source differs'
 jq -n --arg path "$marker" --arg sha "$(sha256sum "$work/profile" | cut -d' ' -f1)" '{path:$path,sha256:$sha}' >> "$work/files.jsonl"
else
 absent "$marker"
fi
files=(rescue-console-login.sh rescue-admin-policy.sh select-uke-userdata.sh)
activations=(uke-rescue-usb.service uke-rescue-console.service)
operator_hash=/usr/lib/uke-rescue/operator-password-hash
if [[ $profile == usb-console ]]; then
 files+=(40-uke-usb-console.conf)
 dump "$operator_hash" "$work/operator"
 grep -Eq 'Type: regular[[:space:]]+Mode:[[:space:]]+0?400([[:space:]]|$)' "$work/stat.txt" || fail 'USB operator verifier mode differs'
 grep -Eq 'Links:[[:space:]]+1[[:space:]]' "$work/stat.txt" || fail 'USB operator verifier link count differs'
 # shellcheck source=../src/image/rescue-admin-policy.sh
 source "$source_dir/rescue-admin-policy.sh"
 uke_rescue_usb_operator_hash "$work/operator" >/dev/null || fail 'invalid USB operator verifier'
 for unit in "${activations[@]}"; do
  absent "/etc/systemd/system/$unit"
  absent "/etc/systemd/system/rescue.target.wants/$unit"
 done
 activations=()
else
 files+=("${activations[@]}" 40-uke-rescue-serial.conf)
 absent "$operator_hash"
 absent /etc/systemd/system/rescue.service.d/40-uke-usb-console.conf
fi
for name in "${files[@]}";do
 case $name in
  rescue-console-login.sh) path=/usr/libexec/uke-rescue/console-login;;
  *.sh) path=/usr/libexec/uke-rescue/$name;;
  *.service) path=/etc/systemd/system/$name;;
  40-uke-usb-console.conf) path=/etc/systemd/system/rescue.service.d/$name;;
  *.conf) path=/etc/modprobe.d/$name;;
 esac
 dump "$path" "$work/file"
 mode=644
 case $name in
  rescue-console-login.sh) mode=755;;
  # Both original root-private heredocs (umask077) and installed readable
  # configuration are valid. Neither grants another account write access.
  *.service|*.conf) mode='6(00|44)';;
 esac
 grep -Eq "Type: regular[[:space:]]+Mode:[[:space:]]+0?$mode([[:space:]]|$)" "$work/stat.txt" || fail "rescue file permissions differ: $path"
 cmp "$source_dir/$name" "$work/file" || fail "rescue differs from the reviewed source: $name"
 jq -n --arg path "$path" --arg sha "$(sha256sum "$work/file" | cut -d' ' -f1)" '{path:$path,sha256:$sha}' >> "$work/files.jsonl"
 unlink "$work/file"
done
dump /etc/shadow "$work/shadow"
awk -F: '$1=="root"{n++;if(NF!=9||$2!~/^[!*]/)bad=1} END{exit n!=1||bad}' "$work/shadow" || fail 'rescue root account is not locked'
dump /etc/passwd "$work/passwd"
awk -F: '$3>=1000&&$3<65534{exit 1}' "$work/passwd" || fail 'rescue includes a human account'
for unit in "${activations[@]}";do
 debugfs -R "stat /etc/systemd/system/rescue.target.wants/$unit" "$image" > "$work/stat.txt" 2>&1
 grep -Fxq "Fast link dest: \"../$unit\"" "$work/stat.txt" || fail 'rescue activation link differs'
done
# A full pass remains read-only; checking it again also catches accidental writes
# by inspection tools. No debugfs write mode is used anywhere above.
[[ $(sha256sum "$image" | cut -d' ' -f1) == "$hash" ]] || fail 'inspection changed the rescue image'
jq -n --arg hash "$hash" --arg source_hash "$source_hash" --arg super_hash "$super_hash" --arg profile "$profile" --slurpfile files "$work/files.jsonl" '
 {schema_version:1,artifact_kind:"uke-rescue-console-source-readback",rescue_raw_sha256:$hash,
 installed_root_profile:$profile,
 source_rescue_raw_sha256:$source_hash,seed_super_sparse_sha256:$super_hash,
 source_scripts_verified:true,unit_files_verified:true,locked_root_verified:true,
 human_account_absent:true,activation_links_verified:true,inspection_read_only:true,
 files:$files,password_authentication_tested:false,usb_carrier_tested:false,
 operating_system_boot_tested:false,chroot_repair_tested:false} |
 if $profile=="linux" then . + {installed_root_profile:$profile} else . end' > "$receipt"
printf 'Rescue source files, locked root, activation and unchanged image verified; USB boot/authentication remain separate.\n'

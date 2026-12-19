#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

verify_archive() {
    local actual
    actual=$(sha256sum < "$archive")
    [[ ${actual%% *} == "${expected,,}" ]] || fail 'ZIP digest differs from the release receipt.'
}

extract_bundled_fastboot() {
    local output=$1 member=uke-fastboot-linux-x86_64
    unzip -p "$archive" "$member" > "$output" || fail 'Cannot extract the bundled Uke Fastboot.'
    chmod 0700 "$output"
    "$output" --version >/dev/null ||
        fail 'The bundled Uke Fastboot needs the Fedora fmt runtime (libfmt.so.12). For guided installation, set FASTBOOT to a compatible client.'
}

enable_fastboot() {
    local host_dir=$HOME/.local/libexec/uke-fastboot entry=$HOME/.local/bin/fastboot
    local listing launcher=$host_dir/fastboot-update
    [[ $(uname -sm) == 'Linux x86_64' ]] || fail 'This setup requires Fedora x86_64.'
    listing=$(unzip -Z1 "$archive") || fail 'Cannot read the Fastboot ZIP.'
    [[ $(grep -Fxc 'uke-fastboot-linux-x86_64' <<< "$listing") == 1 ]] ||
        fail 'Expected one bundled Uke Fastboot executable.'
    if [[ -e $entry || -L $entry ]]; then
        [[ -L $entry && $(readlink -- "$entry") == "$launcher" ]] ||
            fail "A Fastboot command already exists at $entry."
    fi
    mkdir -p -- "$host_dir" "${entry%/*}"
    setup_dir=$(mktemp -d "$host_dir/.setup.XXXXXXXX")
    trap 'find "$setup_dir" -depth -delete' EXIT
    extract_bundled_fastboot "$setup_dir/client"
    cat > "$setup_dir/launcher" <<'LAUNCHER'
#!/usr/bin/env bash
if [[ $# == 2 && $1 == update && -f $2 ]]; then
    archive=$(realpath -- "$2") || exit 1
    requirements=$(unzip -p "$archive" android-info.txt 2>/dev/null | head -c 4096)
    if [[ $requirements == $'require product=uke\n'* && $requirements == *$'\nrequire partition-size:userdata='* ]]; then
        exec "$HOME/.local/libexec/uke-fastboot/client" -S 96M "$@"
    fi
fi
exec /usr/bin/fastboot "$@"
LAUNCHER
    chmod 0700 "$setup_dir/launcher"
    mv -fT -- "$setup_dir/client" "$host_dir/client"
    mv -fT -- "$setup_dir/launcher" "$launcher"
    [[ -L $entry && $(readlink -- "$entry") == "$launcher" ]] || ln -s -- "$launcher" "$entry"
    printf 'Open a new terminal and run fastboot update ARCHIVE.zip. The ~/.local/bin directory must precede /usr/bin in PATH.\n'
}

sparse_member_bytes() {
    local member=$1 entries data blocks count
    local -a h
    entries=$(unzip -Z1 "$archive") || return 1
    [[ $(grep -Fxc -- "$member" <<< "$entries") == 1 ]] || return 1
    # Only read the sparse header. Unzip may receive SIGPIPE after that prefix.
    data=$(set +o pipefail; unzip -p "$archive" "$member" |
        od -An -v -N28 -tu1 | tr '\n' ' ') || return 1
    read -r -a h <<< "$data"
    [[ ${#h[@]} == 28 && "${h[*]:0:16}" == '58 255 38 237 1 0 0 0 28 0 12 0 0 16 0 0' ]] || return 1
    blocks=$((h[16] + (h[17]<<8) + (h[18]<<16) + (h[19]<<24)))
    count=$((h[20] + (h[21]<<8) + (h[22]<<16) + (h[23]<<24)))
    (( blocks > 0 && blocks <= 512 * 1024 * 256 && count > 0 )) || return 1
    printf '%s\n' "$((blocks*4096))"
}

backup_android_folders() {
    local directory=$1 helper actual folder needed_kib available verification_hash
    shift
    mkdir "$directory/.verification"
    helper=$directory/.verification/android-backup-manifest.sh
    unzip -p "$archive" android-backup-manifest.sh | head -c 1031 > "$helper" ||
        fail 'Cannot read the backup verifier from the ZIP.'
    actual=$(sha256sum < "$helper")
    [[ ${actual%% *} == 2883537a13b8106e65a35b5d733b0f9106e30a83ad8dc83ea7afd3c0688e1812 ]] ||
        fail 'Backup verifier digest differs from the installer.'
    for folder in "$@"; do
        adb -s "$serials" shell -T -e none "cd /sdcard && sh -s -- $folder" < "$helper" |
            LC_ALL=C sort > "$directory/.verification/$folder.android.tsv" ||
            fail "Cannot inventory Android $folder. Review the backup at $directory."
        [[ -s $directory/.verification/$folder.android.tsv ]] ||
            fail "Android returned an empty inventory for $folder."
        needed_kib=$(awk -F '\t' '
            $1=="D" && NF==2 {next}
            $1=="F" && NF==4 && $2 ~ /^[0-9]+$/ {size+=$2; next}
            {bad=1}
            END {if (bad) exit 1; printf "%.0f\n", int((size+1023)/1024)+1048576}
        ' "$directory/.verification/$folder.android.tsv") || fail "Invalid Android inventory for $folder."
        available=$(df -Pk -- "$directory" | awk 'NR == 2 {print $4}')
        [[ $available =~ ^[0-9]{1,15}$ && $needed_kib =~ ^[0-9]{1,15}$ ]] &&
            ((10#$available>=10#$needed_kib)) || fail "Insufficient space for the logical size of Android $folder and reserve."
        adb -s "$serials" pull -a "/sdcard/$folder" "$directory/$folder" ||
            fail "Backup interrupted. Inspect the partial copy at $directory."
        (cd "$directory" && sh "$helper" "$folder") | LC_ALL=C sort > "$directory/.verification/$folder.host.tsv" ||
            fail "Cannot inventory the host copy of $folder at $directory."
        cmp -s "$directory/.verification/$folder.android.tsv" "$directory/.verification/$folder.host.tsv" ||
            fail "Backup contents differ for $folder. Inspect the copy at $directory."
    done
    (cd "$directory/.verification" && sha256sum -- ./*.android.tsv > verified.sha256)
    verification_hash=$(sha256sum < "$directory/.verification/verified.sha256")
    printf '{"schema":1,"format":"uke-android-shared-files-backup","serial":"%s","manifest_list_sha256":"%s"}\n' \
        "$serials" "${verification_hash%% *}" > "$directory/.verification/receipt.json"
    printf 'Android shared files copied and verified at %s.\n' "$directory"
}

profile=
preview=false
resume=
if [[ ${1:-} == --enable-fastboot ]]; then
    [[ $# == 3 && -f $2 && ${3,,} =~ ^[0-9a-f]{64}$ ]] ||
        fail 'Usage: install.sh --enable-fastboot ARCHIVE.zip RELEASE_SHA256'
    archive=$(realpath -- "$2")
    expected=$3
    verify_archive
    enable_fastboot
    exit
fi
if [[ ${1:-} == --resume || ${1:-} == --resume-gpt ]]; then
    [[ $# == 4 && -d $2 ]] || fail 'Usage: install.sh --resume|--resume-gpt REQUEST_DIR ARCHIVE.zip RELEASE_SHA256'
    resume=${1#--}
    record=$2
    shift 2
fi
if [[ ${1:-} == --preview ]]; then preview=true; shift; fi
if [[ ${1:-} == --boot-profile ]]; then
    [[ $preview == false && $# == 4 && ( $2 == capture || $2 == write ) ]] ||
        fail 'Choose the capture or write provisioning profile without --preview.'
    profile=$2
    shift 2
fi
if (( $# == 0 )); then
    read -r -p 'Fedora Fastboot ZIP: ' archive
    read -r -p 'SHA-256 from the trusted release receipt: ' expected
elif (( $# == 2 )); then
    archive=$1
    expected=$2
else
    fail 'Usage: install.sh [--preview] [ARCHIVE.zip RELEASE_SHA256] or install.sh --boot-profile capture|write ARCHIVE.zip RELEASE_SHA256'
fi
[[ -f $archive && ${expected,,} =~ ^[0-9a-f]{64}$ ]] || fail 'A ZIP and its release SHA-256 are required.'
archive=$(realpath -- "$archive")
verify_archive
if [[ -n $resume ]]; then
    here=$(cd -- "$(dirname -- "$0")" && pwd)
    exec bash "$here/install-shared-fastboot.sh" "$archive" "${expected,,}" "$record" - "$resume"
fi

if [[ -z $profile ]]; then
    read -r -p $'1. Yalnızca Fedora\n2. Android + Fedora\n3. Stok düzene dön\n> ' mode
    case $mode in
        1|2|3) ;;
        *) fail 'Unknown installation mode.' ;;
    esac
fi

client=${FASTBOOT:-fastboot}
if [[ -z ${FASTBOOT:-} && -z $profile && $mode == 1 && $(uname -sm) == 'Linux x86_64' ]]; then
    client_member=uke-fastboot-linux-x86_64
    entries=$(unzip -Z1 "$archive") || fail 'Cannot read the Fastboot ZIP.'
    if grep -Fxq "$client_member" <<< "$entries"; then
        [[ $(grep -Fxc "$client_member" <<< "$entries") == 1 ]] || fail 'Duplicate bundled Fastboot executable.'
        client_dir=$(mktemp -d)
        trap 'find "$client_dir" -depth -delete' EXIT
        client=$client_dir/fastboot
        extract_bundled_fastboot "$client"
    elif [[ -x /usr/libexec/uke-fastboot-host/fastboot ]]; then
        client=/usr/libexec/uke-fastboot-host/fastboot
    fi
fi
command -v "$client" >/dev/null || fail 'Install Fastboot or set FASTBOOT to the Uke Fastboot executable.'
fastboot_serials() {
    local devices
    devices=$("$client" devices) || return
    awk '$2 == "fastboot" {print $1}' <<< "$devices"
}
serials=$(fastboot_serials)
if [[ -n ${UKE_EXPECTED_FASTBOOT_SERIAL:-} && $serials != "$UKE_EXPECTED_FASTBOOT_SERIAL" ]]; then
    fail 'Connect the enrolled tablet in bootloader Fastboot mode.'
fi
if [[ -z $serials ]]; then
    command -v adb >/dev/null || fail 'Connect the device in bootloader Fastboot mode.'
    devices=$(adb devices)
    serials=$(awk '$2 == "device" {print $1}' <<< "$devices")
    [[ $serials =~ ^[A-Za-z0-9._-]{1,128}$ ]] || fail 'Connect exactly one authorized device in ADB or Fastboot mode.'
    product=$(adb -s "$serials" shell getprop ro.product.device)
    [[ ${product//$'\r'/} == uke ]] || fail 'ADB did not identify this device as Uke.'
    backup_dirs=()
    read -r -p 'Copy Android shared files before reboot? 1. DCIM  2. Download  3. Both  4. Skip  5. Documents: ' backup_choice
    case $backup_choice in
        1) backup_dirs=(DCIM) ;;
        2) backup_dirs=(Download) ;;
        3) backup_dirs=(DCIM Download) ;;
        4) ;;
        5) backup_dirs=(Documents) ;;
        *) fail 'Invalid backup choice.' ;;
    esac
    if (( ${#backup_dirs[@]} )); then
        read -r -p 'Existing backup destination directory: ' backup_parent
        [[ -d $backup_parent ]] || fail 'Choose an existing local backup directory.'
        backup_parent=$(realpath -- "$backup_parent")
        required=1048576
        for folder in "${backup_dirs[@]}"; do
            usage=$(adb -s "$serials" shell du -sk "/sdcard/$folder") || fail "Cannot measure Android $folder."
            read -r kib _ <<< "$usage"
            [[ $kib =~ ^[0-9]{1,12}$ ]] || fail "Invalid size for Android $folder."
            required=$((required+10#$kib))
        done
        available=$(df -Pk -- "$backup_parent" | awk 'NR == 2 {print $4}')
        [[ $available =~ ^[0-9]{1,15}$ ]] && ((10#$available>=required)) || fail 'Insufficient backup space and reserve.'
        umask 077
        backup=$(mktemp -d "$backup_parent/uke-android-backup.XXXXXXXX")
        backup_android_folders "$backup" "${backup_dirs[@]}"
    fi
    read -r -p 'Reboot the ADB device into bootloader Fastboot? Type YES: ' approval
    [[ $approval == YES ]] || fail 'Cancelled.'
    adb -s "$serials" reboot bootloader
    read -r -p 'Press Enter when the device shows the Fastboot screen. ' _
    [[ $(fastboot_serials) == "$serials" ]] || fail 'Fastboot did not report the same device serial.'
fi
[[ $serials =~ ^[A-Za-z0-9._-]{1,128}$ ]] || fail 'Connect exactly one Fastboot device.'

getvar() {
    local key=$1 response
    response=$("$client" -s "$serials" getvar "$key" 2>&1) || return
    awk -v key="$key" '
        { sub(/^\(bootloader\) /, ""); sub(/\r$/, "") }
        index($0,key ":") == 1 { value=substr($0,length(key)+2); count++ }
        END {
            if (count != 1) exit 1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            print value
        }' <<< "$response"
}
verify_bootloader() {
    [[ $(fastboot_serials) == "$serials" && $(getvar product) == uke && $(getvar is-userspace) == no &&
       $(getvar slot-count) == 2 && $(getvar snapshot-update-status) == none ]] ||
        fail 'Expected the same Uke bootloader with two slots and no pending Android snapshot.'
}

verify_bootloader
if [[ -n $profile ]]; then
    [[ $(getvar unlocked) == yes ]] || fail 'The provisioning image requires an unlocked bootloader.'
    command -v jq >/dev/null || fail 'Install jq to read the provisioning image receipt.'
    member=provision-$profile.img
    receipt=provision-$profile.json
    entries=$(unzip -Z1 "$archive")
    for name in manifest.json "$member" "$receipt"; do
        [[ $(grep -Fxc -- "$name" <<< "$entries") == 1 ]] || fail 'The ZIP does not contain a unique provisioning image and receipt.'
    done
    release=$(unzip -p "$archive" manifest.json | jq -er --arg profile "$profile" --arg member "$member" --arg receipt "$receipt" '
        select(.shared_install_assets.provisioning[$profile]=={boot:$member,receipt:$receipt}) |
        .kernel_release | select(test("^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-unstable$"))')
    image_sha=$(unzip -p "$archive" "$receipt" | jq -er --arg profile "$profile" --arg release "$release" '
        select(.schema_version==1 and .profile==$profile and .release==$release and .bytes==100663296) |
        .sha256 | select(test("^[0-9a-f]{64}$"))')
    work=$(mktemp -d)
    trap 'find "$work" -depth -delete' EXIT
    (( $(df -Pk -- "$work" | awk 'NR==2 {print $4}') >= 1146880 )) || fail 'Insufficient space for the provisioning image and reserve.'
    image=$work/$member
    unzip -p "$archive" "$member" | head -c 100663297 > "$image"
    actual=$(sha256sum < "$image")
    [[ $(stat -c %s -- "$image") == 100663296 && ${actual%% *} == "$image_sha" ]] ||
        fail 'The provisioning image differs from its release receipt.'
    verify_bootloader
    [[ $(getvar unlocked) == yes ]] || fail 'The provisioning image requires an unlocked bootloader.'
    "$client" -s "$serials" boot "$image"
    exit
fi
capacity=$(getvar partition-size:userdata)
partition_bytes() {
    local value=$1 bytes
    [[ $value =~ ^0[xX]0*([0-9a-fA-F]{1,12})$ ]] || return 1
    bytes=$((16#${BASH_REMATCH[1]}))
    (( bytes > 0 && bytes <= 512 * 1024 * 1024 * 1024 )) || return 1
    printf '%s\n' "$bytes"
}

stock_userdata() {
    case $1 in
        "$((0x73d7700000))"|"$((0x37d7700000))"|"$((0x1a767fb000))") return 0 ;;
        *) return 1 ;;
    esac
}

userdata_bytes=$(partition_bytes "$capacity") || fail 'Invalid userdata capacity.'
if [[ $mode != 3 ]]; then
    stock_userdata "$userdata_bytes" || fail 'This userdata capacity does not match a supported stock layout.'
fi

add_partition() {
    local label=$1 filesystem=$2 prompt=$3 minimum=$4 maximum=$5 entered size bytes
    if [[ $label == esp ]]; then entered=512
    else read -r -p "$prompt ($budget_mib MiB available) " entered; fi
    [[ -n $entered ]] || entered=0
    [[ $entered =~ ^(0|[1-9][0-9]{0,5})$ ]] || fail "Invalid MiB value for $label."
    size=$((10#$entered))
    if [[ $label != linux ]] && (( size == 0 )); then return; fi
    (( size >= minimum && size <= maximum && size <= budget_mib )) ||
        fail "$label must use $minimum to $maximum MiB and fit the space remaining for Fedora."
    case $label in
        linux_boot|esp|fedora_rescue)
            bytes=$(sparse_member_bytes "$label.img") || fail "The ZIP does not contain a supported $label image."
            (( bytes <= size*1048576 )) || fail "The $label image exceeds the selected partition size."
            ;;
    esac
    budget_mib=$((budget_mib-size))
    rows+=("$(printf '{"role":"%s","size":"%s","unit":"MiB","filesystem":"%s"}' "$label" "$size" "$filesystem")")
    printf '  %s: %s MiB\n' "$label" "$size"
}

if [[ $mode != 1 ]]; then
    printf '%s\n' 'Temiz kurulum Android userdata içeriğini siler.'
    rows=()
    stock_manifest_hash=
    original_capture=-
    if [[ $mode == 2 ]]; then
        action=setup
        entries=$(unzip -Z1 "$archive")
        mib=1048576
        root_bytes=$(sparse_member_bytes userdata.img) || fail 'The ZIP does not contain a supported Fedora sparse root image.'
        root_min_mib=$(((root_bytes+mib-1)/mib))
        if (( root_min_mib < 40960 )); then root_min_mib=40960; fi
        budget_mib=$((userdata_bytes/mib-65536-4))
        original_budget=$budget_mib
        (( budget_mib >= root_min_mib+512 )) || fail 'Not enough space for the Fedora ZIP and Android userdata.'
        printf 'Fedora ve ek bölümler için en çok %s MiB. Android için en az 64 GiB kalır.\n' "$budget_mib"
        printf '  uke_boot_state: 4 MiB (açılış tercihleri ve güncelleme kaydı)\n'
        add_partition linux ext4 "Fedora kökü (sistem ve dosyalar), MiB [en az $root_min_mib]:" "$root_min_mib" "$((budget_mib-512))"
        add_partition esp fat32 'Required EFI system partition' 512 512
        read -r -p 'İsteğe bağlı ek bölümleri ayarlamak ister misiniz? [e/H]: ' extra
        case $extra in
            e|E)
                if [[ $(grep -Fxc linux_boot.img <<< "$entries") == 1 ]]; then
                    add_partition linux_boot ext4 'Ayrı /boot (Fedora boot dosyaları), MiB [boş: atla]:' 512 "$budget_mib"
                fi
                add_partition linux_swap linux-swap 'Ayrı swap (sabit takas alanı), MiB [boş: Fedora swap dosyası]:' 1024 "$budget_mib"
                if [[ $(grep -Fxc fedora_rescue.img <<< "$entries") == 1 ]]; then
                    add_partition fedora_rescue raw 'Fedora kurtarma (bağımsız kurtarma imajı), MiB [boş: atla]:' 1 "$budget_mib"
                fi
                ;;
            ''|h|H) ;;
            *) fail 'E veya H girin.' ;;
        esac
        projected_userdata=$((userdata_bytes/mib*mib-(original_budget-budget_mib+4)*mib))
        ! stock_userdata "$projected_userdata" || fail 'Choose a size that does not leave a stock userdata capacity.'
        printf 'Android userdata için yaklaşık %s MiB kalır.\n' "$((projected_userdata/mib))"
    else
        action=restore-default
        ! stock_userdata "$userdata_bytes" || fail 'Stock userdata capacity is already present.'
        state_bytes=$(partition_bytes "$(getvar partition-size:uke_boot_state)") || fail 'Cannot identify the shared boot state partition.'
        (( state_bytes == 4194304 )) || fail 'Unexpected shared boot state capacity.'
        partition_bytes "$(getvar partition-size:linux)" >/dev/null || fail 'Cannot identify the Fedora partition.'
        read -r -p 'Orijinal Uke GPT yedeğinin dizini: ' original_backup
        original_capture=$original_backup
        if [[ -f $original_backup/capture.json && -d $original_backup/gpt ]]; then
            original_backup=$original_backup/gpt
        elif [[ $(basename -- "$original_backup") == gpt && -f $(dirname -- "$original_backup")/capture.json ]]; then
            original_capture=$(dirname -- "$original_backup")
        fi
        [[ -d $original_backup && -s $original_backup/manifest.json && -s $original_backup/partition-table.json && -s $original_backup/SHA256SUMS ]] ||
            fail 'A native original GPT backup is required for the stock restore preview.'
        stock_manifest_hash=$(sha256sum < "$original_backup/manifest.json")
        stock_manifest_hash=${stock_manifest_hash%% *}
    fi
    read -r -p 'İstek ve doğrulama kaydı için mevcut dizin: ' destination
    [[ -d $destination ]] || fail 'Choose an existing local directory.'
    destination=$(realpath -- "$destination")
    verify_bootloader
    [[ $(partition_bytes "$(getvar partition-size:userdata)") == "$userdata_bytes" ]] ||
        fail 'Userdata capacity changed while preparing the request.'
    verify_archive
    umask 077
    record=$(mktemp -d "$destination/uke-partition-request-XXXXXXXX")
    partitions=$(IFS=,; printf '%s' "${rows[*]}")
    printf '{"schema":1,"format":"uke-android-fedora-request","action":"%s","advanced":false,"keep_userdata":true,"userdata_filesystem":"f2fs","partitions":[%s]}\n' \
        "$action" "$partitions" > "$record/request.json"
    request_hash=$(sha256sum < "$record/request.json")
    printf '{"schema":1,"format":"uke-fastboot-partition-request-receipt","serial":"%s","archive_sha256":"%s","request_sha256":"%s","observed_userdata_bytes":%s,"stock_gpt_manifest_sha256":"%s"}\n' \
        "$serials" "${expected,,}" "${request_hash%% *}" "$userdata_bytes" "$stock_manifest_hash" > "$record/receipt.json"
    printf 'Bölüm isteği kaydedildi: %s\n' "$record"
    entries=$(unzip -Z1 "$archive")
    if [[ $preview == false ]] && grep -Fxq provision-capture.img <<< "$entries" && grep -Fxq provision-write.img <<< "$entries"; then
        here=$(cd -- "$(dirname -- "$0")" && pwd)
        exec bash "$here/install-shared-fastboot.sh" "$archive" "${expected,,}" "$record" "$original_capture"
    fi
    printf '%s\n' 'Bu adım önizlemedir. Uygulama için PC aracının gerçek GPT ve yedeği doğrulaması gerekir.'
    exit 0
fi

if [[ $preview == true ]]; then
    printf '%s\n' 'Yalnızca Fedora kurulumu stok bölüm düzenini kullanır.'
    exit 0
fi
printf 'Target %s. The Fedora installation replaces super and userdata.\n' "$serials"
read -r -p 'Verify your backups, then type ERASE USERDATA to install: ' approval
[[ $approval == 'ERASE USERDATA' ]] || fail 'Cancelled.'
verify_bootloader
[[ $(partition_bytes "$(getvar partition-size:userdata)") == "$userdata_bytes" ]] ||
    fail 'Userdata capacity changed while preparing the installation.'
verify_archive
"$client" -s "$serials" update "$archive"

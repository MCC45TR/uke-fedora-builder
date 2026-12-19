#!/usr/bin/env bash
# Exercise ADB copy verification and the destructive consent boundary.
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
profile=$repo/configs/images/rawhide-fastboot
mkdir "$work/bin" "$work/archive"
cp "$profile/android-backup-manifest.sh" "$work/archive/"
(cd "$work/archive"; zip -q "$work/fedora.zip" android-backup-manifest.sh)
archive=$work/fedora.zip
digest=$(sha256sum < "$archive")
digest=${digest%% *}
printf 'echo changed\n' >> "$work/archive/android-backup-manifest.sh"
(cd "$work/archive"; zip -q "$work/tampered.zip" android-backup-manifest.sh)
tampered=$work/tampered.zip
tampered_digest=$(sha256sum < "$tampered")
tampered_digest=${tampered_digest%% *}
export PATH=$work/bin:$PATH FASTBOOT=$work/bin/fastboot TEST_SOURCE=$work/sdcard TEST_LOG=$work/transport.log
mkdir -p "$TEST_SOURCE/DCIM/Boş albüm" "$TEST_SOURCE/Download"
printf 'image bytes\n' > "$TEST_SOURCE/DCIM/Kış [1].jpg"
printf 'hidden entry\n' > "$TEST_SOURCE/Download/.private file"

cat > "$FASTBOOT" <<'MOCK'
#!/usr/bin/env bash
set -eu
printf 'fastboot %s\n' "$*" >> "$TEST_LOG"
if [[ $1 == --version ]]; then exit 0; fi
if [[ $1 == devices ]]; then
    if [[ -f $TEST_REBOOT ]]; then printf 'uke-fixture\tfastboot\n'; fi
    exit 0
fi
[[ $1 == -s && $2 == uke-fixture ]]
if [[ $3 == update ]]; then
    [[ -f $TEST_REBOOT && -f $4 ]]
    exit
fi
[[ $3 == getvar ]]
case "$4" in
    product) value=uke;;
    is-userspace) value=no;;
    slot-count) value=2;;
    snapshot-update-status) value=none;;
    partition-size:userdata) value=0x1a767fb000;;
    *) exit 1;;
esac
printf '%s: %s\n' "$4" "$value" >&2
MOCK
cat > "$work/bin/adb" <<'MOCK'
#!/usr/bin/env bash
set -eu
printf 'adb %s\n' "$*" >> "$TEST_LOG"
if [[ $1 == devices ]]; then printf 'List of devices attached\nuke-fixture\tdevice\n'; exit; fi
[[ $1 == -s && $2 == uke-fixture ]]
case $3 in
    shell)
        case $4 in
            getprop) [[ $5 == ro.product.device ]]; printf 'uke\n';;
            du) [[ $5 == -sk && $6 == /sdcard/* ]]; du -sk "$TEST_SOURCE/${6#/sdcard/}";;
            -T)
                [[ $5 == -e && $6 == none && $7 == 'cd /sdcard && sh -s -- '* ]]
                cd "$TEST_SOURCE"
                if [[ ${TEST_SPARSE:-0} == 1 ]]; then
                    set -o pipefail
                    sh -s -- "${7##* }" | awk -F '\t' 'BEGIN{OFS="\t"} $1=="F" {$2=999999999999999} {print}'
                    exit
                fi
                exec sh -s -- "${7##* }"
                ;;
            *) exit 1;;
        esac
        ;;
    pull)
        [[ $4 == -a && $5 == /sdcard/* && ! -e $6 ]]
        cp -a "$TEST_SOURCE/${5#/sdcard/}" "$6"
        if [[ ${TEST_CORRUPT:-0} == 1 ]]; then printf 'changed\n' >> "$6/Kış [1].jpg"; fi
        ;;
    reboot)
        [[ $4 == bootloader ]]
        touch "$TEST_REBOOT"
        if [[ -n ${TEST_CHANGE_ARCHIVE:-} ]]; then printf 'changed\n' >> "$TEST_CHANGE_ARCHIVE"; fi
        ;;
    *) exit 1;;
esac
MOCK
chmod 700 "$FASTBOOT" "$work/bin/adb"

exercise() {
    local host=$1 case_name target record manifest_hash
    shift
    for case_name in valid corrupt omitted-folder tampered sparse refused-erase changed-archive; do
        target=$work/$host/$case_name
        mkdir -p "$target"
        export TEST_REBOOT=$target/rebooted
        : > "$TEST_LOG"
        case "$case_name" in
            valid)
                printf '1\n3\n%s\nYES\n\nERASE USERDATA\n' "$target" |
                    "$@" "$archive" "$digest" > "$target/log" 2>&1 || { cat "$target/log" >&2; exit 1; }
                record=("$target/"uke-android-backup*)
                [[ ${#record[@]} == 1 && -f ${record[0]}/.verification/verified.sha256 ]]
                (cd "${record[0]}/.verification"; sha256sum -c verified.sha256)
                manifest_hash=$(sha256sum < "${record[0]}/.verification/verified.sha256")
                jq -e --arg hash "${manifest_hash%% *}" '.schema==1 and .format=="uke-android-shared-files-backup" and .serial=="uke-fixture" and .manifest_list_sha256==$hash' \
                    "${record[0]}/.verification/receipt.json" >/dev/null
                cmp "$TEST_SOURCE/DCIM/Kış [1].jpg" "${record[0]}/DCIM/Kış [1].jpg"
                [[ -d "${record[0]}/DCIM/Boş albüm" && -f "${record[0]}/Download/.private file" ]]
                grep -Fq 'fastboot -s uke-fixture update' "$TEST_LOG"
                ;;
            corrupt)
                if printf '1\n1\n%s\nYES\n\nERASE USERDATA\n' "$target" |
                    TEST_CORRUPT=1 "$@" "$archive" "$digest" > "$target/log" 2>&1; then exit 1; fi
                grep -Fq 'Backup contents differ for DCIM' "$target/log"
                record=("$target/"uke-android-backup*)
                [[ ! -e $TEST_REBOOT && ! -e ${record[0]}/.verification/verified.sha256 ]]
                ;;
            omitted-folder)
                if printf '1\n5\n%s\nYES\n\nERASE USERDATA\n' "$target" |
                    "$@" "$archive" "$digest" > "$target/log" 2>&1; then exit 1; fi
                [[ ! -e $TEST_REBOOT ]]
                ;;
            tampered)
                if printf '1\n1\n%s\nYES\n\nERASE USERDATA\n' "$target" |
                    "$@" "$tampered" "$tampered_digest" > "$target/log" 2>&1; then exit 1; fi
                grep -Eq 'Cannot read the backup verifier|Backup verifier digest differs' "$target/log"
                [[ ! -e $TEST_REBOOT ]]
                ;;
            sparse)
                if printf '1\n1\n%s\nYES\n\nERASE USERDATA\n' "$target" |
                    TEST_SPARSE=1 "$@" "$archive" "$digest" > "$target/log" 2>&1; then exit 1; fi
                grep -Fq 'Insufficient space for the logical size' "$target/log"
                [[ ! -e $TEST_REBOOT ]]
                if grep -Fq 'adb -s uke-fixture pull' "$TEST_LOG"; then exit 1; fi
                ;;
            refused-erase)
                if printf '1\n1\n%s\nYES\n\nCANCEL\n' "$target" |
                    "$@" "$archive" "$digest" > "$target/log" 2>&1; then exit 1; fi
                grep -Fq 'Cancelled' "$target/log"
                [[ -f $TEST_REBOOT ]]
                ;;
            changed-archive)
                cp "$archive" "$target/changed.zip"
                if printf '1\n4\nYES\n\nERASE USERDATA\n' |
                    TEST_CHANGE_ARCHIVE="$target/changed.zip" "$@" "$target/changed.zip" "$digest" > "$target/log" 2>&1; then exit 1; fi
                grep -Fq 'ZIP digest differs from the release receipt' "$target/log"
                [[ -f $TEST_REBOOT ]]
                ;;
        esac
        if [[ $case_name != valid ]] && grep -Fq 'fastboot -s uke-fixture update' "$TEST_LOG"; then exit 1; fi
    done
    printf '%s verified backup, corruption, missing source, helper integrity, space and erase consent passed\n' "$host"
}

exercise bash bash "$profile/install.sh"
if [[ $(uname -sm) == 'Linux x86_64' ]]; then
    bundle=$work/bundle.zip
    cp "$archive" "$bundle"
    cp "$FASTBOOT" "$work/archive/uke-fastboot-linux-x86_64"
    (cd "$work/archive"; zip -q "$bundle" uke-fastboot-linux-x86_64)
    bundle_hash=$(sha256sum < "$bundle")
    export TEST_REBOOT=$work/bundle-connected
    touch "$TEST_REBOOT"
    : > "$TEST_LOG"
    printf '1\nERASE USERDATA\n' |
        env -u FASTBOOT bash "$profile/install.sh" "$bundle" "${bundle_hash%% *}"
    grep -Fxq 'fastboot --version' "$TEST_LOG"
    grep -Fxq "fastboot -s uke-fixture update $bundle" "$TEST_LOG"
fi
pwsh=${PWSH:-pwsh}
if command -v "$pwsh" >/dev/null; then
    exercise powershell "$pwsh" -NoLogo -NoProfile -File "$profile/install.ps1"
fi

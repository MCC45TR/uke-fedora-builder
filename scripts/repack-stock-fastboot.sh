#!/usr/bin/env bash
# Update the installation metadata of an already verified singleboot series.
set -Eeuo pipefail
export LC_ALL=C
[[ $# == 1 && -d $1 ]]
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
profile=$repo/configs/images/rawhide-fastboot
directory=$(realpath -- "$1")
archives=("$directory/"*.zip)
[[ ${#archives[@]} == 1 && -f ${archives[0]} ]]
old=${archives[0]}
if unzip -p "$old" android-info.txt | cmp -s - "$profile/android-info.txt"; then
    exit 0
fi
if ! unzip -p "$old" android-info.txt | awk '
    /^require partition-size:userdata=/ {count++; print "require unlocked=yes"; next}
    {print}
    END {if (count!=1) exit 1}
' | cmp -s - "$profile/android-info.txt"; then
    echo 'Unrecognized legacy installation requirements.' >&2
    exit 1
fi
unzip -p "$old" fastboot-info.txt | cmp - "$profile/fastboot-info.txt"
jq -e '.boot_profile=="userdata-super" and .shared_install_assets==null' "$directory/manifest.json" >/dev/null
archive_name=${old##*/}
stamp=$(TZ=Europe/Istanbul date +%d%m%y-%H%M)
new_name=${archive_name%-??????-????.zip}-$stamp.zip
[[ $new_name != "$archive_name" && ! -e $directory/$new_name ]]
work=$(mktemp -d "$directory/.repack.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
original_digest=$(sha256sum < "$old")
original_digest=${original_digest%% *}
cp "$profile/android-info.txt" "$profile/install.sh" "$work/"
jq --arg original "$original_digest" '
    . + {direct_fastboot_layout:"stock-gpt-only",direct_fastboot_exact_capacity_check:false,
         repack_source_sha256:$original}
' "$directory/manifest.json" > "$work/manifest.json"
super_bytes=$(jq -er '.images["super.img"].expanded_bytes | select(type=="number" and .>0)' "$directory/manifest.json")
printf 'This archive requires at least %s bytes in super.\n\n' "$super_bytes" > "$work/direct-install"
sed "s/ARCHIVE_NAME/$new_name/g" "$profile/direct-install.txt.in" >> "$work/direct-install"
awk -v intro="$work/direct-install" '
    /^Use Android SDK Platform-Tools / {
        if (++found != 1) exit 1
        skip=1
        while ((getline line < intro)>0) print line
        close(intro)
    }
    /^In the default Android \+ Fedora layout/ {if (skip) print ""; skip=0; ended=1}
    !skip {print}
    END {if (found!=1 || !ended || skip) exit 1}
' "$directory/README.txt" | sed "s/$archive_name/$new_name/g" > "$work/README.txt"
unzip -p "$old" SHA256SUMS > "$work/old-sums"
awk '$2!="android-info.txt" && $2!="install.sh" && $2!="manifest.json" &&
     $2!="README.txt" && $2!="uke-fastboot-linux-x86_64" &&
     $2!="uke-fastboot-linux-x86_64-notices.tar.xz"' "$work/old-sums" > "$work/kept-sums"
(
    cd "$work"
    cat kept-sums > SHA256SUMS
    sha256sum android-info.txt install.sh manifest.json README.txt >> SHA256SUMS
)
members=$(unzip -Z1 "$old")
obsolete=()
for member in uke-fastboot-linux-x86_64 uke-fastboot-linux-x86_64-notices.tar.xz; do
    if grep -Fxq "$member" <<< "$members"; then
        obsolete+=("$member")
    fi
done
if ((${#obsolete[@]})); then zip -q -d "$old" "${obsolete[@]}"; fi
(cd "$work"; zip -q "$old" android-info.txt install.sh manifest.json README.txt SHA256SUMS)
mv -- "$old" "$directory/$new_name"
cp "$work/manifest.json" "$work/README.txt" "$directory/"
(cd "$directory"; sha256sum "$new_name" README.txt manifest.json > SHA256SUMS)

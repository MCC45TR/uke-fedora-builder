#!/usr/bin/env bash
# No real users or privileged mounts. Build a fixture inside a throwaway user namespace.
set -euo pipefail
if [[ ${1:-} != inside ]];then
    work=$(mktemp -d /tmp/tmp.XXXXXXXXXX)
    trap 'chmod -R u+rwX "$work" 2>/dev/null || true; find "$work" -depth -delete' EXIT
    unshare --map-auto --map-root-user --mount --pid --fork --net /usr/bin/bash "$0" inside "$work"
    exit
fi
[[ $(id -u) == 0 && $2 == /tmp/tmp.* && -d $2 && ! -L $2 ]]
root=$2
trap 'if [[ -d $root/home/ada ]];then rmdir "$root/home/ada";fi' EXIT
dir=$root/etc/uke-mobile-enrollment
mkdir -p "$root"/{dev,home,usr/bin,lib64} "$dir"
touch "$root/dev/null"
for cmd in bash stat awk sync id tr grep getent mv unlink mkdir chown;do
    path=/usr/bin/$cmd
    cp -L "$path" "$root/usr/bin/"
    ldd "$path" |awk '/=> \// {print $3} /^[[:space:]]*\// {print $1}' |while read -r lib;do
        cp -L --parents "$lib" "$root"
    done
done
cp "$(dirname "$0")/../src/public/mobile-account.sh" "$root/enroll"
cat >"$root/usr/bin/useradd" <<'SH'
#!/usr/bin/bash
set -eu
[[ $* == '--create-home --uid 1000 --user-group --groups wheel ada' ]]
echo 'ada:x:1000:1000::/home/ada:/usr/bin/bash' >>/etc/passwd
echo 'ada:x:1000:' >>/etc/group
echo 'ada:!!:20000::::::' >>/etc/shadow
mkdir /home/ada
chown 1000 /home/ada
exit 1
SH
cat >"$root/usr/bin/chpasswd" <<'SH'
#!/usr/bin/bash
set -eu
[[ $# == 1 && $1 == --encrypted ]]
IFS=: read -r name hash
[[ $name == ada && $hash == '$y$'* ]]
printf 'root:!:::::::\nada:%s:20000::::::\n' "$hash" >/etc/shadow
SH
chmod 0755 "$root/usr/bin/"{useradd,chpasswd}
printf 'root:x:0:0::/root:/usr/bin/bash\n' >"$root/etc/passwd"
printf 'wheel:x:10:ada\n' >"$root/etc/group"
printf 'root:!:::::::\n' >"$root/etc/shadow"
chmod 700 "$dir"
printf 'uke-mobile-v1\n' >"$dir/pending"
printf 'ada\n$y$j9T$abcdefghijklmnopqrstuv$%043d\n' 0 >"$dir/request"
chmod 600 "$dir/"{pending,request}
run(){ PATH=/usr/bin chroot "$root" /usr/bin/bash /enroll; }
deny(){ if run;then echo "unexpected success" >&2;exit 1;fi; }
chmod 644 "$dir/request"
deny
chmod 600 "$dir/request"
printf 'old:x:1011:1011::/home/old:/usr/bin/bash\n' >>"$root/etc/passwd"
deny
[[ ! -e $dir/creating ]]
sed -i '/^old:/d' "$root/etc/passwd"
deny
[[ -e $dir/creating && -d $root/home/ada ]]
sed -i 's/ada:!!:/ada:active:/' "$root/etc/shadow"
deny
grep -q '^ada:active:' "$root/etc/shadow"
sed -i 's/ada:active:/ada:!!:/' "$root/etc/shadow"
run
[[ -f $dir/complete && ! -e $dir/request && ! -e $dir/pending && ! -e $dir/creating ]]
deny
echo 'PASS Mobile first boot, isolated interrupted creation, no replacement or replay'

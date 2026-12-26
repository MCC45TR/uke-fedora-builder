#!/usr/bin/bash
# SPDX-License-Identifier: MIT
set -euo pipefail
umask 077
cd "$(dirname "$0")"
out=$(realpath -m "${1:?output directory}")
font=${FONT:-/usr/share/fonts/google-noto/NotoSans-Regular.ttf}
./build.sh "$out/host"
(cd "$out/host"; ./health-test)
(cd "$out/host"; ./light-test)
(cd "$out/host"; ./disk-test)
(cd "$out/host"; ./install-test)
(cd "$out/host"; ./ui-test)
rustc --edition 2021 -D warnings --test carrier.rs -o "$out/host/test-carrier"
"$out/host/test-carrier"
rustc --edition 2021 -D warnings -O -C strip=symbols carrier.rs -o "$out/host/carrier"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$tmp/key"
openssl pkey -in "$tmp/key" -pubout -out "$tmp/public.pem"
mkdir -p "$tmp"/{old,clean}/{etc,usr/lib/uke,home,var} "$tmp/old"/{opt,home/test}
for d in "$tmp/old" "$tmp/clean";do
 printf '%064d\n' 1 > "$d/usr/lib/uke/reset-baseline"
 touch "$d/usr/lib/uke/updated" "$d"/etc/{shadow,group,gshadow}
 echo 'root:x:0:0:root:/root:/bin/bash' > "$d/etc/passwd"
done
echo 'test:x:1000:1000::/home/test:/bin/bash' >> "$tmp/old/etc/passwd"
touch "$tmp/old/home/test/document" "$tmp/old/opt/added"
for mode in keep-files keep-system;do
 ./reset-bundle.sh "$mode" "$tmp/clean" "$tmp/key" "$tmp/$mode.uke"
done
UKE_RESET_FIXTURE=$tmp "$out/host/tests" --include-ignored --skip installed_policy --skip unprivileged_terminal
unshare -Ur "$out/host/tests" --ignored installed_policy
"$out/host/tests" --ignored unprivileged_terminal
"$out/host/recovery" --preview 99 "$font"
if [[ ${2:-} == arm64 ]];then
 ./build.sh "$out/arm" arm64
 (cd "$out/arm"; "$SENEMOS_QEMU" -L "$SENEMOS_ARM64_ROOT" ./health-test)
 (cd "$out/arm"; "$SENEMOS_QEMU" -L "$SENEMOS_ARM64_ROOT" ./light-test)
 (cd "$out/arm"; "$SENEMOS_QEMU" -L "$SENEMOS_ARM64_ROOT" ./disk-test)
 (cd "$out/arm"; "$SENEMOS_QEMU" -L "$SENEMOS_ARM64_ROOT" ./install-test)
 (cd "$out/arm"; "$SENEMOS_QEMU" -L "$SENEMOS_ARM64_ROOT" ./ui-test)
 "${SENEMOS_QEMU:?}" -L "$SENEMOS_ARM64_ROOT" "$out/arm/tests" --test-threads=1
 unshare -Ur "$SENEMOS_QEMU" -L "$SENEMOS_ARM64_ROOT" "$out/arm/tests" --ignored installed_policy
 "$SENEMOS_QEMU" -L "$SENEMOS_ARM64_ROOT" "$out/arm/recovery" --preview 99 "$font"
fi

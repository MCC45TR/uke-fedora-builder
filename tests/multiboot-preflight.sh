#!/usr/bin/env bash
set -Eeuo pipefail
base=$(cd "$(dirname "$0")/.." && pwd)
installer=$base/configs/images/multiboot/install.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export PATH=$work:$PATH TRACE=$work/trace
cat > "$work/fastboot" <<'MOCK'
#!/usr/bin/env bash
echo "$*" >>"$TRACE"
[[ $1 == -s && $2 == unit && $3 == getvar ]] || exit 9
case $4 in
    product) value=${PRODUCT-uke};; is-userspace) value=no;; slot-count) value=2;;
    current-slot) value=a;; snapshot-update-status) value=none;;
    partition-size:esp) value=${ESP-0x20000000};;
    partition-size:linux) value=${LINUX-0x200000000};;
    *) exit 2;;
esac
[[ -n $value ]] || exit 1
echo "(bootloader) $4: $value" >&2
MOCK
chmod +x "$work/fastboot"
exercise() {
    "$@" unit 536870912 8589934592
    for setting in ESP= LINUX= ESP=0x1000 LINUX=0x1000 PRODUCT=foreign ESP=bogus LINUX=0x0; do
        if env "$setting" "$@" unit 536870912 8589934592 >"$work/result" 2>&1; then exit 1; fi
        if [[ $setting == *= ]]; then grep -q 'Required Linux partitions were not found' "$work/result"; fi
    done
}
exercise "$installer"
if command -v "${PWSH:-pwsh}" >/dev/null; then
    exercise "${PWSH:-pwsh}" -NoLogo -NoProfile -File "${installer%.sh}.ps1"
fi
if grep -v '^-s unit getvar ' "$TRACE"; then exit 1; fi

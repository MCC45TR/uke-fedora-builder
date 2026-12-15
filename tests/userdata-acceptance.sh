#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=src/public/userdata-acceptance.sh
source "$(dirname "$0")/../src/public/userdata-acceptance.sh"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
unit=uke-userdata-accept.service
mkdir -p "$root"/{etc/systemd/system,usr/bin,usr/lib/systemd/system}
touch "$root/usr/bin/uke-kernel-update" "$root/usr/lib/systemd/system/graphical.target"
chmod +x "$root/usr/bin/uke-kernel-update"
if public_userdata_acceptance "$root"; then exit 1; fi
cat > "$root/usr/lib/systemd/system/$unit" <<'UNIT'
[Unit]
OnFailure=uke-userdata-fallback.service
[Service]
ExecStart=/usr/bin/uke-kernel-update boot-watch
[Install]
WantedBy=graphical.target
UNIT
public_userdata_acceptance "$root"
public_userdata_acceptance "$root"
ln -s /dev/null "$root/etc/systemd/system/$unit"
if public_userdata_acceptance "$root" 2>/dev/null; then exit 1; fi
echo 'Offline singleboot acceptance enabled. Missing and masked watchers refused.'

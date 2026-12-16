#!/usr/bin/env bash
# Metadata and CLI only: no container, compiler or RPM generation.
# shellcheck disable=SC2034,SC1091
set -Eeuo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=../src/public/channel.sh
source "$root/src/public/channel.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
policy=$root/configs/public-build.json
for channel in stable dev; do
    public_channel "$channel" "$policy"
    case $channel in stable) expected=uke-linux;; dev) expected=uke-linux-dev;; esac
    [[ $PUBLIC_PROJECT == "$expected" && $PUBLIC_FINGERPRINT =~ ^[0-9A-F]{40}$ ]]
done
[[ $PUBLIC_FINGERPRINT == 67F63EFD4602A9FC1D506C9F323C18871901F98C ]]
public_worker_tools dev "$policy" public
[[ $PUBLIC_TOOLS_PROJECT == uke-linux && $PUBLIC_TOOLS_FINGERPRINT == 30DFB81A724CE0762F9DF77F844A293E5068FAFE ]]
[[ $PUBLIC_TOOLS_DIGEST =~ ^[a-f0-9]{64}$ && $PUBLIC_PROJECT == uke-linux-dev && $PUBLIC_FINGERPRINT != "$PUBLIC_TOOLS_FINGERPRINT" ]]
public_worker_tools dev "$policy" copr-frozen
[[ $PUBLIC_TOOLS_PROJECT == uke-linux-dev && $PUBLIC_TOOLS_FINGERPRINT == "$PUBLIC_FINGERPRINT" && -z $PUBLIC_TOOLS_DIGEST ]]
for invalid in '.build_tools.worker_channel="unstable"' 'del(.build_tools.worker_rpm_sha256)' '.channels.dev.project="uke-linux-unstable"'; do
    jq "$invalid" "$policy" > "$work/worker.json"
    if public_worker_tools dev "$work/worker.json" public; then exit 1; fi
done
if public_channel invalid "$policy"; then exit 1; fi
jq '.channels.dev=.channels.stable' "$policy" > "$work/alias.json"
if public_channel dev "$work/alias.json"; then echo 'Test-repository alias admitted' >&2; exit 1; fi
jq '.channels.dev.fingerprint=.channels.stable.fingerprint' "$policy" > "$work/key.json"
if public_channel dev "$work/key.json"; then echo 'Wrong Dev key admitted' >&2; exit 1; fi
# shellcheck source=../src/image/core.sh
source "$root/src/image/core.sh"
# shellcheck source=../src/public/entry.sh
source "$root/src/public/entry.sh"
# shellcheck disable=SC2329
bootstrap() { exit 90; }
for target in image kernel; do
    (public_main --build "$target" --channel unstable --dry-run) > "$work/plan"
    grep -F 'Kernel input: signed dev RPMs (latest)' "$work/plan" >/dev/null
done
for options in '--kernel 7.3.0' '--reuse-kernel' '--kernel-profile el2-require' '--release 44 --kernel-rpm latest' '--release 45 --kernel-rpm latest'; do
    status=0
    # Intentional splitting of fixed fixture arguments.
    # shellcheck disable=SC2086
    (public_main --channel unstable $options --dry-run) > "$work/refused" 2>&1 || status=$?
    ((status > 0 && status < 90))
done
for release in 44 45; do
    status=0
    (public_main --channel unstable --release "$release" --build kernel --yes) > "$work/refused" 2>&1 || status=$?
    ((status > 0 && status < 90))
done
bash "$root/tests/public-root-packages.sh"
bash "$root/tests/public-copr-root-contract.sh"
echo 'Two pinned channels, Dev repository defaults and alias/key/source/release refusals passed; no builds ran.'

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Exercise the PC receiver and the Senemos file-fixture responder together.
set -Eeuo pipefail
[[ $# == 2 ]] || { echo 'Usage: gpt-capture.sh CAPTURE_FIXTURE_TOOL GPT_TOOL' >&2; exit 2; }
capture_tool=$(realpath -e -- "$1")
gpt_tool=$(realpath -e -- "$2")
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d "$repo/.gpt-capture-test.XXXXXXXX")
socat_pid=''
responder_pid=''
cleanup() {
    if [[ -n $responder_pid ]]; then kill "$responder_pid" 2>/dev/null || :; fi
    if [[ -n $socat_pid ]]; then kill "$socat_pid" 2>/dev/null || :; fi
    find "$work" -depth -delete
}
trap cleanup EXIT
disk=$work/fixture.raw
truncate -s 64M "$disk"
printf 'label: gpt\nunit: sectors\n\nstart=2048, size=4096, name=super\nstart=6144, size=6144, name=userdata\n' |
    sfdisk --sector-size 4096 --no-reread --no-tell-kernel "$disk" >/dev/null
printf 'GET GPT1\n' | "$capture_tool" "$disk" 4096 > "$work/expected"

socat PTY,raw,echo=0,link="$work/pc" PTY,raw,echo=0,link="$work/tablet" 2> "$work/pty.log" &
socat_pid=$!
for ((i=0;i<30;++i)); do
    [[ -c $work/pc && -c $work/tablet ]] && break
    sleep 0.1
done
[[ -c $work/pc && -c $work/tablet ]]
"$capture_tool" "$disk" 4096 <> "$work/tablet" >&0 &
responder_pid=$!
bash "$repo/src/image/capture-gpt-serial.sh" "$work/pc" "$gpt_tool" "$work/received"
wait "$responder_pid"
responder_pid=
cmp "$work/expected" "$work/received/capture.bin"

if printf 'WRITEGPT\n' | "$capture_tool" "$disk" 4096 > "$work/refused"; then exit 1; fi
[[ ! -s $work/refused ]]
cp --sparse=always --reflink=auto "$disk" "$work/broken-gpt.raw"
printf 'X' | dd of="$work/broken-gpt.raw" bs=4096 seek="$((64*1024*1024/4096-1))" conv=notrunc status=none
if printf 'GET GPT1\n' | "$capture_tool" "$work/broken-gpt.raw" 4096 > "$work/refused"; then exit 1; fi
[[ ! -s $work/refused ]]
cp "$work/expected" "$work/bad"
printf '\177' | dd of="$work/bad" bs=1 seek="$(( $(stat -c %s "$work/bad") - 1 ))" conv=notrunc status=none
if bash "$repo/src/image/import-gpt-capture.sh" "$gpt_tool" "$work/bad" "$work/refused-output"; then exit 1; fi
[[ ! -e $work/refused-output ]]

pwsh=${PWSH:-pwsh}
if command -v "$pwsh" >/dev/null; then
    reader=$repo/configs/images/rawhide-fastboot/capture-gpt.ps1
    "$pwsh" -NoProfile -File "$reader" -CaptureFile "$work/expected" -OutputPath "$work/powershell"
    cmp "$work/expected" "$work/powershell"
    if "$pwsh" -NoProfile -File "$reader" -CaptureFile "$work/bad" -OutputPath "$work/ps-refused" \
            > "$work/powershell-refusal.log" 2>&1; then exit 1; fi
    [[ ! -e $work/ps-refused ]]
fi
printf 'GPT transport, metadata readback, unknown request and corruption checks passed.\n'

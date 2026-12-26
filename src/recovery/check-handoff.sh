#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Exercise the prepared Uke selector that the generic virt machine skips.
set -euo pipefail
src=$(realpath -e "$1/arch/arm64/kernel")
cmd=$(sed -n 's/^CONFIG_CMDLINE="\(.*\)"$/\1/p' "$2")
if grep -qx "CONFIG_INITRAMFS_FORCE=y" "$2";then
    [[ $cmd == "rdinit=/usr/lib/systemd/systemd "* ]]
    normal=1
else
    [[ $cmd == "rdinit=/init "* ]]
    normal=0
fi
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
gcc -x c -DPAIRED="$normal" -Wall -Werror -I"$src" -o "$tmp/select" - <<'C'
#include <assert.h>
#include <string.h>
#define UKE_INIT
#define COMMAND_LINE_SIZE 2048
#include "uke-super-root-selector.h"
int main(int argc,char **argv){
    char line[COMMAND_LINE_SIZE]={0};
    assert(argc==2 && strlen(argv[1])<sizeof(line));
    strcpy(line,argv[1]);
    const char handoff[]="senemos.root=userdata androidboot.slot_suffix=_b";
    assert(uke_select_root(line,sizeof(line),handoff,sizeof(handoff))>=0);
    assert(strstr(line,PAIRED ? "rdinit=/usr/lib/systemd/systemd " : "rdinit=/init "));
    assert(strstr(line,PAIRED ? " rw " : " ro "));
    assert(strstr(line,"androidboot.slot_suffix=_b"));
    strcpy(line,argv[1]);
    const char duplicate[]="androidboot.slot_suffix=_a androidboot.slot_suffix=_b";
    assert(uke_select_root(line,sizeof(line),duplicate,sizeof(duplicate))<0);
}
C
"$tmp/select" "$cmd"

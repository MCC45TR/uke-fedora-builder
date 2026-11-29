#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
export LC_ALL=C SOURCE_DATE_EPOCH=1
umask 077

fail() { printf 'ChromeOS board capsule: %s\n' "$*" >&2; exit 1; }

[[ $# == 3 && -f $1 && -d $2 && ! -e $3 && ! -L $3 ]] ||
    fail "usage: ${0##*/} VERIFIED_ROOT_A CHROMIUMOS_CONFIG_HOST_SOURCES NEW_OUTPUT_DIR"
root_image=$(realpath -e -- "$1")
source=$(realpath -e -- "$2")
metadata=$(realpath -e -- "${BASH_SOURCE[0]%/*}/chromeos-uke-board.json")
output=$(realpath -m -- "$3")

# ChromiumOS platform2 1b3e1790af4b464d08c97ef2d388c0698389fac2.
(cd "$source" && sha256sum --check --strict -) <<'HASHES'
ed11390a517c79350398c03c01114ac9f9100d1ac1fbe96950fa58f887508918  configfs.py
2cae0f15f93e8b17841ee29e8fb5bc7e0a736a670585e0e4495148816edf25da  identity_table.py
HASHES
work=$(mktemp -d -- "${output%/*}/.cros-board.XXXXXXXX")
trap 'find "$work" -depth -delete' EXIT
cd -- "$work"
mkdir data result original
python3 -IB - "$source" "$metadata" <<'PYTHON'
import json
from pathlib import Path
import sys
import tarfile

sys.path.insert(0, sys.argv[1])
from configfs import WriteConfigFSTar
from identity_table import WriteIdentityStruct

config = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
with open("data/identity.bin", "wb") as identity:
    WriteIdentityStruct(config, identity)
with tarfile.open("configfs.tar", "w") as contents:
    WriteConfigFSTar(config, "v1", contents)
PYTHON
mksquashfs - data/configfs.img -tar -comp gzip -noappend -no-exports -no-xattrs -all-root -processors 1 \
    < configfs.tar
chmod 644 data/*

for file in identity.bin configfs.img; do
    path=/usr/share/chromeos-config/$file
    debugfs -R "dump $path original/$file" "$root_image" >> root.log 2>&1
    debugfs -R "ea_get -f $file.context $path security.selinux" "$root_image" >> root.log 2>&1
    [[ -s original/$file && -s $file.context ]] || fail "missing reference $file or SELinux label"
done
cmp -n 4 original/identity.bin data/identity.bin || fail 'identity table version differs from ROOT-A'

mke2fs -q -F -t ext4 -b 4096 -d data result/board.ext4 2048
for file in identity.bin configfs.img; do
    debugfs -w -R "ea_set -f $file.context /$file security.selinux" result/board.ext4 >> capsule.log 2>&1
    debugfs -R "ea_get -f $file.readback /$file security.selinux" result/board.ext4 >> capsule.log 2>&1
    debugfs -R "dump /$file $file.readback.data" result/board.ext4 >> capsule.log 2>&1
    cmp "$file.context" "$file.readback"
    cmp "data/$file" "$file.readback.data"
done
e2fsck -fn result/board.ext4
(cd original && sha256sum identity.bin configfs.img) > result/root-inputs.sha256
(cd data && sha256sum identity.bin configfs.img) > result/board-files.sha256
(cd result && sha256sum board.ext4 root-inputs.sha256 board-files.sha256 > SHA256SUMS)
mv -nT -- result "$output"
[[ ! -e result ]] || fail 'the output directory appeared during staging'

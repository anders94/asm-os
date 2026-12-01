#!/usr/bin/env bash
# Check the ext2 partition of an asm-os disk image with the host's e2fsck.
#   usage: fsck.sh IMAGE
set -euo pipefail
img=$1
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
start=$(sgdisk -i 2 "$img" | awk '/First sector/ {print $3}')
end=$(sgdisk -i 2 "$img" | awk '/Last sector/ {print $3}')
dd if="$img" of="$tmp" bs=512 skip="$start" count=$((end - start + 1)) status=none
e2fsck -fn "$tmp"

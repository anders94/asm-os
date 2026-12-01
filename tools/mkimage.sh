#!/usr/bin/env bash
# Build the GPT disk image:  part 1 = ESP (FAT16), part 2 = ext2 root.
# usage: mkimage.sh OUT.img BOOTX64.EFI KERNEL.BIN ROOTFS_DIR
set -euo pipefail
out=$1 efi=$2 kernel=$3 rootfs=$4
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

ESP_START=2048            # sectors
ESP_MIB=32
EXT2_START=$((ESP_START + ESP_MIB * 2048))
EXT2_MIB=94
TOTAL_MIB=128

python3 "$here/mkfat.py" "$tmp/esp.img" $ESP_MIB \
    /EFI/BOOT/BOOTX64.EFI="$efi" /ASMOS/KERNEL.BIN="$kernel"

mke2fs -q -F -t ext2 -E no_copy_xattrs -b 1024 -I 128 -O none -L asmos -d "$rootfs" \
    "$tmp/ext2.img" ${EXT2_MIB}M

rm -f "$out"
truncate -s ${TOTAL_MIB}M "$out"
sgdisk -o \
    -n 1:$ESP_START:+${ESP_MIB}M -t 1:ef00 -c 1:ESP \
    -n 2:$EXT2_START:+${EXT2_MIB}M -t 2:8300 -c 2:asmos-root \
    "$out" >/dev/null
dd if="$tmp/esp.img" of="$out" bs=512 seek=$ESP_START conv=notrunc status=none
dd if="$tmp/ext2.img" of="$out" bs=512 seek=$EXT2_START conv=notrunc status=none

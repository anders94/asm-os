#!/usr/bin/env bash
# Run the image under QEMU with OVMF, mimicking an Incus VM (q35, virtio
# devices behind PCIe root ports).
# usage: run-qemu.sh IMAGE [extra qemu args...]
# env:   SMP (default 4), MEM (default 512M), GDB=1 (wait for gdb on :1234),
#        HEADLESS=1 (no stdio serial; use SERIAL=unix:path or file:path)
set -euo pipefail
img=$1; shift
build=$(dirname "$img")
SMP=${SMP:-4}
MEM=${MEM:-512M}

vars="$build/OVMF_VARS.fd"
[ -f "$vars" ] || cp /usr/share/OVMF/OVMF_VARS_4M.fd "$vars"

if [ -w /dev/kvm ]; then
    accel=(-accel kvm -cpu host)
else
    accel=(-accel tcg,thread=multi -cpu max)
fi

serial=(-serial mon:stdio)
[ -n "${SERIAL:-}" ] && serial=(-serial "$SERIAL")
dbg=()
[ -n "${GDB:-}" ] && dbg=(-s -S)

exec qemu-system-x86_64 \
    -machine q35 "${accel[@]}" -smp "$SMP" -m "$MEM" \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$vars" \
    -drive if=none,id=disk0,format=raw,file="$img" \
    -device pcie-root-port,id=rp1,chassis=1,slot=1 \
    -device pcie-root-port,id=rp2,chassis=2,slot=2 \
    -device virtio-blk-pci,bus=rp1,drive=disk0,disable-legacy=on,bootindex=0 \
    -netdev user,id=net0,hostfwd=tcp::8080-:80,hostfwd=tcp::7007-:7 \
    -device virtio-net-pci,bus=rp2,netdev=net0,disable-legacy=on \
    -display none -no-reboot "${serial[@]}" "${dbg[@]}" "$@"

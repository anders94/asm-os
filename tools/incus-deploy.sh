#!/usr/bin/env bash
# Deploy build/asmos.img as an Incus VM.
#   usage: incus-deploy.sh IMAGE            (re)create and start the VM
# env:    NAME (default asmos), CPUS (4), MEM (1GiB), CONSOLE=1 to attach
#
# The raw GPT image is wrapped as an Incus "split" VM image (metadata tarball
# + qcow2 disk). The root disk is switched to virtio-blk (Incus defaults to
# virtio-scsi, which asm-os does not drive) and secure boot is disabled since
# our loader is unsigned.
set -euo pipefail
img=$1
NAME=${NAME:-asmos}
CPUS=${CPUS:-4}
MEM=${MEM:-1GiB}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/metadata.yaml" <<META
architecture: x86_64
creation_date: $(date +%s)
properties:
  description: asm-os (x86-64 assembly OS)
  os: asm-os
  release: dev
META
tar -C "$tmp" -cJf "$tmp/metadata.tar.xz" metadata.yaml
qemu-img convert -f raw -O qcow2 "$img" "$tmp/rootfs.img"

incus delete --force "$NAME" >/dev/null 2>&1 || true
incus image delete "$NAME" >/dev/null 2>&1 || true
incus image import "$tmp/metadata.tar.xz" "$tmp/rootfs.img" --alias "$NAME" >/dev/null

incus init "$NAME" "$NAME" --vm \
    -c security.secureboot=false \
    -c limits.cpu="$CPUS" \
    -c limits.memory="$MEM" \
    -d root,io.bus=virtio-blk >/dev/null

if [ -n "${CONSOLE:-}" ]; then
    exec incus start "$NAME" --console
fi
incus start "$NAME"
echo "started VM '$NAME' ($CPUS CPUs, $MEM)."
echo "  serial console:  incus console $NAME      (detach: ctrl+a q)"
echo "  DHCP lease:      incus network list-leases incusbr0"

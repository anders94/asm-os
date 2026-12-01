; =============================================================================
; asm-os kernel - single translation unit; every module is %included here.
; =============================================================================
bits 64
default rel

%include "kernel.inc"

section .cmdtab progbits alloc noexec nowrite align=8
cmdtab_start:

%include "entry.asm"
%include "kmain.asm"
%include "serial.asm"
%include "print.asm"
%include "spinlock.asm"
%include "util.asm"
%include "cpu.asm"
%include "mm/pmm.asm"
%include "mm/vmm.asm"
%include "mm/heap.asm"
%include "acpi.asm"
%include "apic.asm"
%include "sched.asm"
%include "smp.asm"
%include "shell.asm"
%include "rtc.asm"
%include "pci.asm"
%include "virtio/virtio.asm"
%include "virtio/blk.asm"
%include "fs/bcache.asm"
%include "fs/ext2.asm"
%include "fs/vfs.asm"
%include "fs/fscmds.asm"
%include "net/netdev.asm"
%include "net/ip.asm"
%include "net/dhcp.asm"
%include "net/tcp.asm"
%include "net/netcmds.asm"

section .cmdtab
cmdtab_end:

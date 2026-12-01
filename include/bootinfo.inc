; boot_info: handed from the UEFI loader (boot/efi.asm) to the kernel.
; All addresses are PHYSICAL. The kernel reaches them via the direct map.
%ifndef BOOTINFO_INC
%define BOOTINFO_INC

BOOTINFO_MAGIC      equ 0x4F464E49534D5341      ; 'ASMSINFO'
KERNEL_MAGIC        equ 0x4C4E524B534D5341      ; 'ASMSKRNL'

KERNEL_VBASE        equ 0xFFFFFFFF80000000      ; kernel link address
DIRECT_MAP          equ 0xFFFF800000000000      ; phys 0 maps here

struc bootinfo
    .magic          resq 1
    .mmap           resq 1      ; phys addr of UEFI memory map
    .mmap_size      resq 1      ; bytes
    .mmap_descsz    resq 1      ; size of one EFI_MEMORY_DESCRIPTOR
    .rsdp           resq 1      ; phys addr of ACPI 2.0 RSDP (0 if none)
    .kernel_phys    resq 1      ; phys base of kernel image (2 MiB aligned)
    .kernel_size    resq 1      ; bytes reserved for kernel (2 MiB multiple)
    .trampoline     resq 1      ; phys addr of 2 low pages (<1 MiB) for AP boot
    .pml4           resq 1      ; phys addr of active PML4
    .phys_limit     resq 1      ; bytes of phys space covered by the direct map
    .fb_base        resq 1      ; GOP framebuffer (0 if none)
    .fb_width       resd 1
    .fb_height      resd 1
    .fb_pitch       resd 1      ; pixels per scanline
    .fb_pad         resd 1
endstruc

; Kernel image header (first 32 bytes of kernel.bin, emitted by linker.ld)
;   +0  magic  KERNEL_MAGIC
;   +8  memory size (file + bss), bytes
;   +16 entry offset from image start
;   +24 reserved

; EFI memory types we care about
EFI_LOADER_CODE         equ 1
EFI_LOADER_DATA         equ 2
EFI_BOOT_CODE           equ 3
EFI_BOOT_DATA           equ 4
EFI_CONVENTIONAL        equ 7
EFI_ACPI_RECLAIM        equ 9

; EFI_MEMORY_DESCRIPTOR field offsets
EMD_TYPE                equ 0
EMD_PHYS                equ 8
EMD_VIRT                equ 16
EMD_PAGES               equ 24
EMD_ATTR                equ 32

%endif

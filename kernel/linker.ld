/* asm-os kernel: linked at -2 GiB, loaded by boot/efi.asm at a 2 MiB aligned
   physical address. The first 32 bytes form the header the loader checks. */
OUTPUT_FORMAT(elf64-x86-64)
ENTRY(kernel_entry)

SECTIONS
{
    . = 0xFFFFFFFF80000000;
    _kernel_start = .;

    .text : {
        QUAD(0x4C4E524B534D5341)            /* 'ASMSKRNL' */
        QUAD(_kernel_end - _kernel_start)   /* memory size incl. bss */
        QUAD(kernel_entry - _kernel_start)  /* entry offset */
        QUAD(0)
        *(.text .text.*)
    }

    .rodata ALIGN(4096) : { *(.rodata .rodata.*) *(.cmdtab) }
    .data   ALIGN(4096) : { *(.data .data.*) }
    _file_end = .;
    .bss    ALIGN(4096) (NOLOAD) : { *(.bss .bss.*) *(COMMON) }

    . = ALIGN(4096);
    _kernel_end = .;

    /DISCARD/ : { *(.note*) *(.comment*) *(.eh_frame*) }
}

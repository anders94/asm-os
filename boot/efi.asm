; =============================================================================
; asm-os UEFI loader (BOOTX64.EFI)
;
; A PE32+ EFI application built with `nasm -f bin`. File offsets equal RVAs
; (FileAlignment == SectionAlignment == 0x1000) so every label is its RVA.
; All code is RIP-relative; the .reloc section is empty, so the firmware may
; load us anywhere.
;
; Steps:
;   1. read \ASMOS\KERNEL.BIN from the volume we were loaded from
;   2. copy it to a 2 MiB aligned physical region (zeroing bss)
;   3. find ACPI 2.0 RSDP, GOP framebuffer, reserve low pages for AP trampoline
;   4. build page tables: identity + direct map of RAM, kernel at -2 GiB
;   5. GetMemoryMap + ExitBootServices, load CR3, jump to kernel
;
; Uses the Microsoft x64 calling convention for firmware calls.
; =============================================================================
bits 64
default rel
org 0

%include "bootinfo.inc"

IMAGE_BASE      equ 0x10000000

; ---- EFI table offsets ------------------------------------------------------
ST_CONOUT       equ 64
ST_BOOTSVC      equ 96
ST_NCFG         equ 104
ST_CFGTAB       equ 112

BS_ALLOCPAGES   equ 40
BS_GETMEMMAP    equ 56
BS_ALLOCPOOL    equ 64
BS_HANDLEPROTO  equ 152
BS_EXITBS       equ 232
BS_SETWATCHDOG  equ 256
BS_LOCATEPROTO  equ 320

CO_OUTSTRING    equ 8

LI_DEVHANDLE    equ 24

SFS_OPENVOL     equ 8
FP_OPEN         equ 8
FP_CLOSE        equ 16
FP_READ         equ 32
FP_GETPOS       equ 48
FP_SETPOS       equ 56

GOP_MODE        equ 24
GM_INFO         equ 8
GM_FBBASE       equ 24
GI_HRES         equ 4
GI_VRES         equ 8
GI_PPSL         equ 32

ALLOC_ANY       equ 0
ALLOC_MAX       equ 1

; =============================================================================
; PE headers
; =============================================================================
dos_hdr:
    db 'MZ'
    times 0x3C-($-$$) db 0
    dd pe_hdr

pe_hdr:
    db 'PE', 0, 0
    dw 0x8664                       ; Machine: x86-64
    dw 2                            ; NumberOfSections
    dd 0, 0, 0                      ; timestamp, symtab, nsyms
    dw opt_end - opt_hdr            ; SizeOfOptionalHeader
    dw 0x0222                       ; EXECUTABLE | LARGE_ADDR | DEBUG_STRIPPED
opt_hdr:
    dw 0x020B                       ; PE32+
    db 0, 0
    dd code_end - code_start        ; SizeOfCode
    dd 0, 0
    dd efi_main                     ; AddressOfEntryPoint
    dd code_start                   ; BaseOfCode
    dq IMAGE_BASE
    dd 0x1000                       ; SectionAlignment
    dd 0x1000                       ; FileAlignment
    dw 0, 0, 0, 0, 0, 0
    dd 0
    dd image_end                    ; SizeOfImage
    dd code_start                   ; SizeOfHeaders
    dd 0                            ; CheckSum
    dw 10                           ; Subsystem: EFI application
    dw 0                            ; DllCharacteristics
    dq 0x100000, 0x1000, 0x100000, 0x1000
    dd 0
    dd 16                           ; NumberOfRvaAndSizes
    dq 0, 0, 0, 0, 0                ; export..security
    dd reloc_start, reloc_used      ; base relocation table
    times 10 dq 0
opt_end:

    db '.text', 0, 0, 0
    dd code_end - code_start, code_start
    dd code_end - code_start, code_start
    dd 0, 0
    dw 0, 0
    dd 0xE0000060                   ; code|idata|exec|read|write

    db '.reloc', 0, 0
    dd reloc_used, reloc_start
    dd image_end - reloc_start, reloc_start
    dd 0, 0
    dw 0, 0
    dd 0x42000040                   ; idata|discardable|read

    times 0x1000-($-$$) db 0

; =============================================================================
code_start:

; ms-abi call helpers -------------------------------------------------------
; Frame: rsp is 16-aligned with 0x40 bytes scratch: [rsp+0x20],[rsp+0x28]
; hold stack args 5 and 6.

efi_main:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    and rsp, -16
    sub rsp, 0x40

    mov [image_handle], rcx
    mov [systab], rdx
    mov rax, [rdx + ST_BOOTSVC]
    mov [bootsvc], rax

    ; SetWatchdogTimer(0, 0, 0, NULL) -- don't reboot us after 5 minutes
    xor ecx, ecx
    xor edx, edx
    xor r8d, r8d
    xor r9d, r9d
    call [rax + BS_SETWATCHDOG]

    lea rdx, [s_banner]
    call print

    ; ---- open our boot volume --------------------------------------------
    mov rcx, [image_handle]
    lea rdx, [guid_loaded_image]
    lea r8, [loaded_image]
    mov rax, [bootsvc]
    call [rax + BS_HANDLEPROTO]
    lea rdx, [s_e_li]
    test rax, rax
    js fail

    mov rcx, [loaded_image]
    mov rcx, [rcx + LI_DEVHANDLE]
    lea rdx, [guid_sfs]
    lea r8, [sfs]
    mov rax, [bootsvc]
    call [rax + BS_HANDLEPROTO]
    lea rdx, [s_e_sfs]
    test rax, rax
    js fail

    mov rcx, [sfs]
    lea rdx, [root_dir]
    call [rcx + SFS_OPENVOL]
    lea rdx, [s_e_vol]
    test rax, rax
    js fail

    mov rcx, [root_dir]
    lea rdx, [kfile]
    lea r8, [s_kpath]
    mov r9d, 1                      ; EFI_FILE_MODE_READ
    mov qword [rsp + 0x20], 0
    call [rcx + FP_OPEN]
    lea rdx, [s_e_open]
    test rax, rax
    js fail

    ; file size: seek to end, get position, seek back
    mov rcx, [kfile]
    mov rdx, -1
    call [rcx + FP_SETPOS]
    mov rcx, [kfile]
    lea rdx, [kfile_size]
    call [rcx + FP_GETPOS]
    mov rcx, [kfile]
    xor edx, edx
    call [rcx + FP_SETPOS]

    ; temp buffer for the file (pool, LoaderData)
    mov ecx, EFI_LOADER_DATA
    mov rdx, [kfile_size]
    lea r8, [kfile_buf]
    mov rax, [bootsvc]
    call [rax + BS_ALLOCPOOL]
    lea rdx, [s_e_mem]
    test rax, rax
    js fail

    mov rcx, [kfile]
    lea rdx, [kfile_size]
    mov r8, [kfile_buf]
    call [rcx + FP_READ]
    lea rdx, [s_e_read]
    test rax, rax
    js fail

    mov rcx, [kfile]
    call [rcx + FP_CLOSE]

    ; validate header
    mov rsi, [kfile_buf]
    mov rax, KERNEL_MAGIC
    cmp [rsi], rax
    lea rdx, [s_e_magic]
    jne fail_nostatus

    ; kernel_size = align_up(memsize, 2M)
    mov rax, [rsi + 8]
    add rax, 0x1FFFFF
    and rax, ~0x1FFFFF
    mov [kernel_size], rax

    ; allocate kernel_size + 2M, any address, then align up to 2M
    mov rax, [kernel_size]
    add rax, 0x200000
    shr rax, 12
    mov r8, rax                     ; pages
    mov ecx, ALLOC_ANY
    mov edx, EFI_LOADER_DATA
    lea r9, [kernel_alloc]
    mov rax, [bootsvc]
    call [rax + BS_ALLOCPAGES]
    lea rdx, [s_e_kmem]
    test rax, rax
    js fail

    mov rax, [kernel_alloc]
    add rax, 0x1FFFFF
    and rax, ~0x1FFFFF
    mov [kernel_phys], rax

    ; zero kernel region, copy file in
    mov rdi, [kernel_phys]
    mov rcx, [kernel_size]
    shr rcx, 3
    xor eax, eax
    cld
    rep stosq
    mov rdi, [kernel_phys]
    mov rsi, [kfile_buf]
    mov rcx, [kfile_size]
    rep movsb

    ; ---- ACPI 2.0 RSDP from the configuration table ------------------------
    mov rbx, [systab]
    mov rcx, [rbx + ST_NCFG]
    mov rsi, [rbx + ST_CFGTAB]
    mov rax, [guid_acpi20]
    mov rdx, [guid_acpi20 + 8]
.cfg_loop:
    test rcx, rcx
    jz .cfg_done
    cmp [rsi], rax
    jne .cfg_next
    cmp [rsi + 8], rdx
    jne .cfg_next
    mov rax, [rsi + 16]
    mov [rsdp], rax
    jmp .cfg_done
.cfg_next:
    add rsi, 24
    dec rcx
    jmp .cfg_loop
.cfg_done:
    lea rdx, [s_e_acpi]
    cmp qword [rsdp], 0
    je fail_nostatus

    ; ---- GOP framebuffer (optional) --------------------------------------
    lea rcx, [guid_gop]
    xor edx, edx
    lea r8, [gop]
    mov rax, [bootsvc]
    call [rax + BS_LOCATEPROTO]
    test rax, rax
    js .no_gop
    mov rax, [gop]
    mov rax, [rax + GOP_MODE]
    mov rcx, [rax + GM_FBBASE]
    mov [fb_base], rcx
    mov rax, [rax + GM_INFO]
    mov ecx, [rax + GI_HRES]
    mov [fb_width], ecx
    mov ecx, [rax + GI_VRES]
    mov [fb_height], ecx
    mov ecx, [rax + GI_PPSL]
    mov [fb_pitch], ecx
.no_gop:

    ; ---- low pages for the AP trampoline (must be < 1 MiB) ----------------
    mov qword [trampoline], 0x9FFFF
    mov ecx, ALLOC_MAX
    mov edx, EFI_LOADER_DATA
    mov r8d, 2
    lea r9, [trampoline]
    mov rax, [bootsvc]
    call [rax + BS_ALLOCPAGES]
    lea rdx, [s_e_tramp]
    test rax, rax
    js fail

    ; ---- memory map buffer + preliminary map ------------------------------
    mov qword [mmap_size], 0
    lea rcx, [mmap_size]
    xor edx, edx
    lea r8, [mmap_key]
    lea r9, [mmap_descsz]
    lea rax, [mmap_descver]
    mov [rsp + 0x20], rax
    mov rax, [bootsvc]
    call [rax + BS_GETMEMMAP]       ; expect EFI_BUFFER_TOO_SMALL

    mov rax, [mmap_size]
    add rax, 0x4000 + 0xFFF         ; slack for allocations still to come
    shr rax, 12
    mov [mmap_pages], rax
    mov r8, rax
    mov ecx, ALLOC_ANY
    mov edx, EFI_LOADER_DATA
    lea r9, [mmap_buf]
    mov rax, [bootsvc]
    call [rax + BS_ALLOCPAGES]
    lea rdx, [s_e_mem]
    test rax, rax
    js fail

    call get_mmap
    lea rdx, [s_e_mmap]
    test rax, rax
    js fail

    ; phys_limit = max(end of any descriptor), rounded to 1 GiB, [4 GiB, 512 GiB]
    mov rsi, [mmap_buf]
    mov rcx, [mmap_size]
    xor ebx, ebx
.lim_loop:
    cmp rcx, [mmap_descsz]
    jb .lim_done
    mov eax, [rsi + EMD_TYPE]       ; skip reserved / MMIO / port space
    test eax, eax
    jz .lim_next
    cmp eax, 11
    je .lim_next
    cmp eax, 12
    je .lim_next
    mov rax, [rsi + EMD_PAGES]
    shl rax, 12
    add rax, [rsi + EMD_PHYS]
    cmp rax, rbx
    jbe .lim_next
    mov rbx, rax
.lim_next:
    add rsi, [mmap_descsz]
    sub rcx, [mmap_descsz]
    jmp .lim_loop
.lim_done:
    mov rax, 0x3FFFFFFF
    add rbx, rax
    not rax
    and rbx, rax
    mov rax, 0x100000000
    cmp rbx, rax
    jae .lim_min_ok
    mov rbx, rax
.lim_min_ok:
    mov rax, 0x8000000000
    cmp rbx, rax
    jbe .lim_max_ok
    mov rbx, rax
.lim_max_ok:
    mov [phys_limit], rbx
    shr rbx, 30
    mov [n_gb], rbx

    ; ---- page tables + boot_info: 1 (bootinfo) + 1 PML4 + 1 PDPT + n PDs
    ;      + 1 kernel PDPT + 1 kernel PD
    mov r8, [n_gb]
    add r8, 5
    mov [pt_pages], r8
    mov ecx, ALLOC_ANY
    mov edx, EFI_LOADER_DATA
    lea r9, [pt_base]
    mov rax, [bootsvc]
    call [rax + BS_ALLOCPAGES]
    lea rdx, [s_e_mem]
    test rax, rax
    js fail

    mov rdi, [pt_base]
    mov rcx, [pt_pages]
    shl rcx, 9                      ; qwords
    xor eax, eax
    rep stosq

    ; layout: page 0 bootinfo, 1 PML4, 2 PDPT(low), 3 kPDPT, 4 kPD, 5.. PDs
    mov r12, [pt_base]
    lea r13, [r12 + 0x1000]         ; PML4
    lea r14, [r12 + 0x2000]         ; PDPT low
    lea r15, [r12 + 0x3000]         ; kernel PDPT
    lea rbx, [r12 + 0x4000]         ; kernel PD

    lea rax, [r14 + 3]
    mov [r13 + 0*8], rax            ; identity
    mov [r13 + 256*8], rax          ; direct map
    lea rax, [r15 + 3]
    mov [r13 + 511*8], rax
    lea rax, [rbx + 3]
    mov [r15 + 510*8], rax

    ; low PDs: PD i at r12 + 0x5000 + i*0x1000
    xor ecx, ecx                    ; i
.pd_loop:
    cmp rcx, [n_gb]
    jae .pd_done
    mov rdi, rcx
    shl rdi, 12
    lea rdi, [r12 + rdi + 0x5000]   ; PD i
    lea rax, [rdi + 3]
    mov [r14 + rcx*8], rax
    mov rax, rcx
    shl rax, 30
    or rax, 0x83                    ; P | RW | PS
    xor edx, edx
.pde_loop:
    mov [rdi + rdx*8], rax
    add rax, 0x200000
    inc edx
    cmp edx, 512
    jb .pde_loop
    inc rcx
    jmp .pd_loop
.pd_done:

    ; kernel PD: map kernel_size bytes from kernel_phys
    mov rax, [kernel_phys]
    or rax, 0x83
    mov rcx, [kernel_size]
    shr rcx, 21
    xor edx, edx
.kpd_loop:
    mov [rbx + rdx*8], rax
    add rax, 0x200000
    inc edx
    cmp rdx, rcx
    jb .kpd_loop

    mov [pml4], r13

    lea rdx, [s_exit]
    call print

    ; ---- final memory map + ExitBootServices (retry once on stale key) ----
    mov r12d, 4
.exit_retry:
    call get_mmap
    test rax, rax
    js .exit_fail
    mov rcx, [image_handle]
    mov rdx, [mmap_key]
    mov rax, [bootsvc]
    call [rax + BS_EXITBS]
    test rax, rax
    jns .exited
    dec r12d
    jnz .exit_retry
.exit_fail:
    lea rdx, [s_e_exit]
    jmp fail

.exited:
    cli

    ; fill boot_info (page 0 of pt_base)
    mov rdi, [pt_base]
    mov rax, BOOTINFO_MAGIC
    mov [rdi + bootinfo.magic], rax
    mov rax, [mmap_buf]
    mov [rdi + bootinfo.mmap], rax
    mov rax, [mmap_size]
    mov [rdi + bootinfo.mmap_size], rax
    mov rax, [mmap_descsz]
    mov [rdi + bootinfo.mmap_descsz], rax
    mov rax, [rsdp]
    mov [rdi + bootinfo.rsdp], rax
    mov rax, [kernel_phys]
    mov [rdi + bootinfo.kernel_phys], rax
    mov rax, [kernel_size]
    mov [rdi + bootinfo.kernel_size], rax
    mov rax, [trampoline]
    mov [rdi + bootinfo.trampoline], rax
    mov rax, [pml4]
    mov [rdi + bootinfo.pml4], rax
    mov rax, [phys_limit]
    mov [rdi + bootinfo.phys_limit], rax
    mov rax, [fb_base]
    mov [rdi + bootinfo.fb_base], rax
    mov eax, [fb_width]
    mov [rdi + bootinfo.fb_width], eax
    mov eax, [fb_height]
    mov [rdi + bootinfo.fb_height], eax
    mov eax, [fb_pitch]
    mov [rdi + bootinfo.fb_pitch], eax

    ; entry = KERNEL_VBASE + header.entry_offset
    mov rsi, [kernel_phys]
    mov rbx, [rsi + 16]
    mov rax, KERNEL_VBASE
    add rbx, rax

    mov rax, [pml4]
    mov cr3, rax

    ; rdi = boot_info via direct map
    mov rax, DIRECT_MAP
    add rdi, rax
    xor ebp, ebp
    jmp rbx

; ---------------------------------------------------------------------------
; get_mmap: GetMemoryMap into mmap_buf. Returns EFI status in rax.
get_mmap:
    sub rsp, 0x38
    mov rax, [mmap_pages]
    shl rax, 12
    mov [mmap_size], rax
    lea rcx, [mmap_size]
    mov rdx, [mmap_buf]
    lea r8, [mmap_key]
    lea r9, [mmap_descsz]
    lea rax, [mmap_descver]
    mov [rsp + 0x20], rax
    mov rax, [bootsvc]
    call [rax + BS_GETMEMMAP]
    add rsp, 0x38
    ret

; print: rdx = UTF-16 string
print:
    sub rsp, 0x28
    mov rcx, [systab]
    mov rcx, [rcx + ST_CONOUT]
    call [rcx + CO_OUTSTRING]
    add rsp, 0x28
    ret

; print_hex: rax = value, printed as 16 hex digits
print_hex:
    push rbx
    sub rsp, 0x20
    lea rdi, [hexbuf]
    mov ecx, 16
.l:
    rol rax, 4
    mov ebx, eax
    and ebx, 0xF
    cmp ebx, 10
    jb .d
    add ebx, 'A' - 10 - '0'
.d:
    add ebx, '0'
    mov [rdi], bx
    add rdi, 2
    dec ecx
    jnz .l
    lea rdx, [hexbuf]
    call print
    add rsp, 0x20
    pop rbx
    ret

; fail: rdx = message, rax = EFI status
fail:
    mov rbx, rax
    call print
    lea rdx, [s_status]
    call print
    mov rax, rbx
    call print_hex
    lea rdx, [s_crlf]
    call print
    jmp halt
fail_nostatus:
    call print
halt:
    cli
    hlt
    jmp halt

; ---------------------------------------------------------------------------
; data
align 8
guid_loaded_image:  dd 0x5B1B31A1
                    dw 0x9562, 0x11D2
                    db 0x8E, 0x3F, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B
guid_sfs:           dd 0x964E5B22
                    dw 0x6459, 0x11D2
                    db 0x8E, 0x39, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B
guid_acpi20:        dd 0x8868E871
                    dw 0xE4F1, 0x11D3
                    db 0xBC, 0x22, 0x00, 0x80, 0xC7, 0x3C, 0x88, 0x81
guid_gop:           dd 0x9042A9DE
                    dw 0x23DC, 0x4A38
                    db 0x96, 0xFB, 0x7A, 0xDE, 0xD0, 0x80, 0x51, 0x6A

image_handle:   dq 0
systab:         dq 0
bootsvc:        dq 0
loaded_image:   dq 0
sfs:            dq 0
root_dir:       dq 0
kfile:          dq 0
kfile_size:     dq 0
kfile_buf:      dq 0
kernel_alloc:   dq 0
kernel_phys:    dq 0
kernel_size:    dq 0
rsdp:           dq 0
gop:            dq 0
fb_base:        dq 0
fb_width:       dd 0
fb_height:      dd 0
fb_pitch:       dd 0
                dd 0
trampoline:     dq 0
mmap_buf:       dq 0
mmap_pages:     dq 0
mmap_size:      dq 0
mmap_key:       dq 0
mmap_descsz:    dq 0
mmap_descver:   dq 0
phys_limit:     dq 0
n_gb:           dq 0
pt_base:        dq 0
pt_pages:       dq 0
pml4:           dq 0
hexbuf:         times 17 dw 0

s_banner:   dw __utf16__(`asm-os loader\r\n`), 0
s_exit:     dw __utf16__(`exiting boot services, starting kernel\r\n`), 0
s_kpath:    dw __utf16__(`\\ASMOS\\KERNEL.BIN`), 0
s_status:   dw __utf16__(` status=`), 0
s_crlf:     dw __utf16__(`\r\n`), 0
s_e_li:     dw __utf16__(`error: LoadedImage protocol`), 0
s_e_sfs:    dw __utf16__(`error: SimpleFileSystem protocol`), 0
s_e_vol:    dw __utf16__(`error: OpenVolume`), 0
s_e_open:   dw __utf16__(`error: cannot open \\ASMOS\\KERNEL.BIN`), 0
s_e_read:   dw __utf16__(`error: reading kernel`), 0
s_e_mem:    dw __utf16__(`error: out of memory`), 0
s_e_kmem:   dw __utf16__(`error: cannot allocate kernel memory`), 0
s_e_magic:  dw __utf16__(`error: bad kernel magic\r\n`), 0
s_e_acpi:   dw __utf16__(`error: no ACPI 2.0 RSDP\r\n`), 0
s_e_tramp:  dw __utf16__(`error: cannot allocate low memory for trampoline`), 0
s_e_mmap:   dw __utf16__(`error: GetMemoryMap`), 0
s_e_exit:   dw __utf16__(`error: ExitBootServices`), 0

    align 0x1000, db 0
code_end:

; =============================================================================
; empty base relocation block (image is fully position independent)
reloc_start:
    dd 0x1000                       ; page RVA
    dd 12                           ; block size
    dw 0, 0                         ; IMAGE_REL_BASED_ABSOLUTE padding
reloc_used equ $ - reloc_start
    align 0x1000, db 0
image_end:

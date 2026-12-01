; =============================================================================
; pci.asm - PCI Express enumeration through ECAM, BARs, capabilities, MSI-X
; =============================================================================
PCI_MAX_DEVS        equ 64

struc pcidev
    .cfg            resq 1      ; virtual address of config space
    .bdf            resq 1      ; bus << 8 | dev << 3 | fn
    .vendor         resw 1
    .device         resw 1
    .class          resd 1      ; class << 16 | subclass << 8 | progif
    .msix_table     resq 1      ; virtual address of MSI-X table (0 if none)
    .msix_count     resq 1
endstruc

section .text

; pci_init: map ECAM, enumerate all functions
pci_init:
    PUSH_CALLEE
    mov rdi, [pci_ecam_base]
    test rdi, rdi
    jz .noecam
    mov rsi, [pci_bus_end]
    inc rsi
    shl rsi, 20
    call vmm_map_mmio
    mov [pci_ecam], rax
    mov rbx, [pci_bus_start]
.bus:
    cmp rbx, [pci_bus_end]
    ja .done
    xor r12d, r12d                  ; device
.dev:
    cmp r12d, 32
    jae .nextbus
    xor r13d, r13d                  ; function
.fn:
    cmp r13d, 8
    jae .nextdev
    ; cfg = ecam + (bus<<20 | dev<<15 | fn<<12)
    mov rax, rbx
    shl rax, 20
    mov rcx, r12
    shl rcx, 15
    or rax, rcx
    mov rcx, r13
    shl rcx, 12
    or rax, rcx
    add rax, [pci_ecam]
    mov r14, rax
    cmp word [r14], 0xFFFF
    je .absent
    call .record
    ; single-function device? (header type bit 7 on fn 0)
    test r13d, r13d
    jnz .nextfn
    test byte [r14 + 0x0E], 0x80
    jz .nextdev
.nextfn:
    inc r13d
    jmp .fn
.absent:
    test r13d, r13d
    jz .nextdev
    jmp .nextfn
.nextdev:
    inc r12d
    jmp .dev
.nextbus:
    inc rbx
    jmp .bus
.done:
    POP_CALLEE
    ret
.noecam:
    LSTR rdi, `pci: no ECAM (MCFG) - PCI disabled\n`
    call kputs
    POP_CALLEE
    ret

; record device at r14 (bus rbx, dev r12, fn r13)
.record:
    mov rax, [pci_ndevs]
    cmp rax, PCI_MAX_DEVS
    jae .rec_out
    imul rax, rax, pcidev_size
    lea r15, [pci_devs + rax]
    inc qword [pci_ndevs]
    mov [r15 + pcidev.cfg], r14
    mov rax, rbx
    shl rax, 8
    mov rcx, r12
    shl rcx, 3
    or rax, rcx
    or rax, r13
    mov [r15 + pcidev.bdf], rax
    mov ax, [r14]
    mov [r15 + pcidev.vendor], ax
    mov ax, [r14 + 2]
    mov [r15 + pcidev.device], ax
    mov eax, [r14 + 8]
    shr eax, 8
    mov [r15 + pcidev.class], eax
    ; bridges must forward MMIO and DMA for devices behind them
    mov al, [r14 + 0x0E]
    and al, 0x7F
    cmp al, 1
    jne .rec_out
    or word [r14 + 4], 0x0006
.rec_out:
    ret

; pci_find(edi = vendor, esi = device) -> rax = pcidev or 0
pci_find:
    xor ecx, ecx
    lea rax, [pci_devs]
.l:
    cmp rcx, [pci_ndevs]
    jae .none
    cmp [rax + pcidev.vendor], di
    jne .n
    cmp [rax + pcidev.device], si
    je .out
.n:
    add rax, pcidev_size
    inc rcx
    jmp .l
.none:
    xor eax, eax
.out:
    ret

; pci_enable(rdi = pcidev): memory space + bus master, INTx disabled
pci_enable:
    mov rax, [rdi + pcidev.cfg]
    or word [rax + 4], 0x0406
    ret

; pci_bar_addr(rdi = pcidev, esi = bar index) -> rax = physical address
; (memory BARs only; 64-bit BARs supported)
pci_bar_addr:
    mov rax, [rdi + pcidev.cfg]
    lea rcx, [rax + 0x10 + rsi*4]
    mov eax, [rcx]
    test eax, 1
    jnz .io
    mov edx, eax
    and eax, ~0xF
    and edx, 6
    cmp edx, 4
    jne .out
    mov edx, [rcx + 4]
    shl rdx, 32
    or rax, rdx
.out:
    ret
.io:
    and eax, ~3
    ret

; pci_find_cap(rdi = pcidev, esi = cap id, edx = start offset or 0)
;   -> rax = config offset of capability, 0 if not found
pci_find_cap:
    mov r8, [rdi + pcidev.cfg]
    test byte [r8 + 6], 0x10        ; capabilities list present
    jz .none
    test edx, edx
    jz .first
    movzx eax, byte [r8 + rdx + 1]
    jmp .walk
.first:
    movzx eax, byte [r8 + 0x34]
.walk:
    and eax, ~3
    test eax, eax
    jz .none
    cmp [r8 + rax], sil
    je .out
    movzx eax, byte [r8 + rax + 1]
    jmp .walk
.none:
    xor eax, eax
.out:
    ret

; pci_msix_init(rdi = pcidev) -> rax = number of vectors (0 = no MSI-X)
; Maps the table, masks all entries, enables MSI-X.
pci_msix_init:
    push rbx
    push r12
    mov rbx, rdi
    mov esi, 0x11
    xor edx, edx
    call pci_find_cap
    test rax, rax
    jz .none
    mov r12, rax
    mov rcx, [rbx + pcidev.cfg]
    movzx eax, word [rcx + r12 + 2]
    and eax, 0x7FF
    inc eax
    mov [rbx + pcidev.msix_count], rax
    mov eax, [rcx + r12 + 4]        ; table offset | BIR
    mov esi, eax
    and esi, 7
    and eax, ~7
    push rax
    mov rdi, rbx
    call pci_bar_addr
    pop rcx
    add rax, rcx
    mov rdi, rax
    mov rsi, [rbx + pcidev.msix_count]
    shl rsi, 4
    call vmm_map_mmio
    mov [rbx + pcidev.msix_table], rax
    ; mask every entry
    mov rcx, [rbx + pcidev.msix_count]
.mask:
    dec rcx
    js .masked
    mov rdx, rcx
    shl rdx, 4
    mov dword [rax + rdx + 12], 1
    jmp .mask
.masked:
    ; enable MSI-X, clear function mask
    mov rcx, [rbx + pcidev.cfg]
    mov ax, [rcx + r12 + 2]
    or ax, 0x8000
    and ax, ~0x4000
    mov [rcx + r12 + 2], ax
    mov rax, [rbx + pcidev.msix_count]
    pop r12
    pop rbx
    ret
.none:
    xor eax, eax
    pop r12
    pop rbx
    ret

; pci_msix_set(rdi = pcidev, esi = entry, edx = vector, ecx = dest APIC id)
pci_msix_set:
    mov rax, [rdi + pcidev.msix_table]
    shl esi, 4
    add rax, rsi
    shl ecx, 12
    or ecx, 0xFEE00000
    mov [rax + 0], ecx
    mov dword [rax + 4], 0
    mov [rax + 8], edx
    mov dword [rax + 12], 0         ; unmask
    ret

; cmd: lspci
CMD "lspci", cmd_lspci, "list PCI devices"
cmd_lspci:
    push rbx
    push r12
    xor ebx, ebx
    lea r12, [pci_devs]
.l:
    cmp rbx, [pci_ndevs]
    jae .out
    mov rax, [r12 + pcidev.bdf]
    mov rcx, rax
    shr rcx, 8
    mov rdx, rax
    shr rdx, 3
    and edx, 31
    and eax, 7
    movzx r8d, word [r12 + pcidev.vendor]
    movzx r9d, word [r12 + pcidev.device]
    KLOG `%02x:%02x.%u  %04x:%04x  `, rcx, rdx, rax, r8, r9
    mov eax, [r12 + pcidev.class]
    KLOG `class %06x\n`, rax
    add r12, pcidev_size
    inc rbx
    jmp .l
.out:
    pop r12
    pop rbx
    ret

section .bss
alignb 8
pci_ecam:       resq 1
pci_ndevs:      resq 1
pci_devs:       resb pcidev_size * PCI_MAX_DEVS

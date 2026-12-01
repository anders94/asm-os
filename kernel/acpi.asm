; =============================================================================
; acpi.asm - find MADT (CPUs, IOAPIC, overrides), FADT (PM timer, reset),
;            MCFG (PCIe ECAM)
; =============================================================================
section .text

; acpi_init
acpi_init:
    PUSH_CALLEE
    xor ecx, ecx                    ; default: ISA IRQ n -> GSI n
.isa_default:
    mov [irq_override_gsi + rcx*4], ecx
    inc ecx
    cmp ecx, 16
    jb .isa_default
    mov rax, [boot_info]
    mov rbx, [rax + bootinfo.rsdp]
    P2V rbx
    mov rax, 'RSD PTR '
    cmp [rbx], rax
    jne .bad
    cmp byte [rbx + 15], 2
    jb .rsdt
    mov r12, [rbx + 24]             ; XSDT
    P2V r12
    mov r14d, 8                     ; entry size
    jmp .have_root
.rsdt:
    mov r12d, [rbx + 16]
    P2V r12
    mov r14d, 4
.have_root:
    mov r13d, [r12 + 4]             ; length
    sub r13d, 36
    lea rbp, [r12 + 36]             ; first entry
.tables:
    cmp r13d, r14d
    jb .done
    cmp r14d, 8
    jne .e32
    mov rbx, [rbp]
    jmp .e_have
.e32:
    mov ebx, [rbp]
.e_have:
    P2V rbx
    mov eax, [rbx]
    cmp eax, 'APIC'
    jne .not_madt
    mov rdi, rbx
    call acpi_parse_madt
    jmp .next
.not_madt:
    cmp eax, 'FACP'
    jne .not_fadt
    mov rdi, rbx
    call acpi_parse_fadt
    jmp .next
.not_fadt:
    cmp eax, 'MCFG'
    jne .next
    ; first allocation entry only (segment 0)
    mov rax, [rbx + 44]
    mov [pci_ecam_base], rax
    movzx eax, byte [rbx + 44 + 10]
    mov [pci_bus_start], eax
    movzx eax, byte [rbx + 44 + 11]
    mov [pci_bus_end], eax
.next:
    add rbp, r14
    sub r13d, r14d
    jmp .tables
.done:
    cmp qword [cpu_count], 0
    je .nomadt
    KLOG `acpi: %u CPUs, IOAPIC at %x (gsi %u), LAPIC at %x\n`, [cpu_count], [ioapic_phys], [ioapic_gsi_base], [lapic_phys]
    KLOG `acpi: PM timer port %x (%u-bit), ECAM %x buses %u-%u\n`, [pm_timer_port], [pm_timer_bits], [pci_ecam_base], [pci_bus_start], [pci_bus_end]
    POP_CALLEE
    ret
.bad:
    PANIC "acpi: bad RSDP"
.nomadt:
    PANIC "acpi: no MADT"

; acpi_parse_madt(rdi = table)
acpi_parse_madt:
    push rbx
    push r12
    mov eax, [rdi + 36]
    mov [lapic_phys], rax
    mov r12d, [rdi + 4]
    add r12, rdi                    ; end
    lea rbx, [rdi + 44]
.loop:
    cmp rbx, r12
    jae .done
    movzx eax, byte [rbx]
    cmp al, 0
    je .lapic
    cmp al, 9
    je .x2apic
    cmp al, 1
    je .ioapic
    cmp al, 2
    je .iso
    cmp al, 5
    je .lapic_override
    jmp .next
.lapic:
    test dword [rbx + 4], 1         ; enabled
    jz .next
    movzx eax, byte [rbx + 3]
    jmp .add_cpu
.x2apic:
    test dword [rbx + 8], 1
    jz .next
    mov eax, [rbx + 4]
.add_cpu:
    mov rcx, [cpu_count]
    cmp rcx, MAX_CPUS
    jae .next
    ; skip duplicates (a CPU may appear both as LAPIC and x2APIC)
    xor edx, edx
.dup:
    cmp rdx, rcx
    jae .nodup
    cmp [cpu_apic_ids + rdx*4], eax
    je .next
    inc rdx
    jmp .dup
.nodup:
    mov [cpu_apic_ids + rcx*4], eax
    inc qword [cpu_count]
    jmp .next
.ioapic:
    cmp qword [ioapic_phys], 0
    jne .next                       ; use the first IOAPIC only
    mov eax, [rbx + 4]
    mov [ioapic_phys], rax
    mov eax, [rbx + 8]
    mov [ioapic_gsi_base], rax
    jmp .next
.iso:
    movzx ecx, byte [rbx + 3]       ; source IRQ
    cmp ecx, 16
    jae .next
    mov eax, [rbx + 4]              ; GSI
    mov [irq_override_gsi + rcx*4], eax
    movzx eax, word [rbx + 8]       ; flags
    mov [irq_override_flags + rcx*2], ax
    jmp .next
.lapic_override:
    mov rax, [rbx + 4]
    mov [lapic_phys], rax
.next:
    movzx eax, byte [rbx + 1]
    test eax, eax
    jz .done
    add rbx, rax
    jmp .loop
.done:
    pop r12
    pop rbx
    ret

; acpi_parse_fadt(rdi = table)
acpi_parse_fadt:
    mov eax, [rdi + 76]             ; PM_TMR_BLK
    mov [pm_timer_port], rax
    mov dword [pm_timer_bits], 24
    test dword [rdi + 112], 1 << 8  ; TMR_VAL_EXT
    jz .no32
    mov dword [pm_timer_bits], 32
.no32:
    ; reset register (ACPI 2.0+, flags bit 10 RESET_REG_SUP)
    cmp dword [rdi + 4], 129
    jb .out
    test dword [rdi + 112], 1 << 10
    jz .out
    mov al, [rdi + 116]             ; address space id
    mov [acpi_reset_space], al
    mov rax, [rdi + 116 + 4]
    mov [acpi_reset_addr], rax
    mov al, [rdi + 128]
    mov [acpi_reset_value], al
.out:
    ret

; acpi_reboot: try the FADT reset register, then the 0xCF9 port, then
; the keyboard controller, then a triple fault.
acpi_reboot:
    cli
    cmp qword [acpi_reset_addr], 0
    je .cf9
    cmp byte [acpi_reset_space], 1  ; system I/O
    jne .cf9
    mov rdx, [acpi_reset_addr]
    mov al, [acpi_reset_value]
    out dx, al
.cf9:
    mov dx, 0xCF9
    mov al, 0x06
    out dx, al
    mov al, 0xFE
    out 0x64, al
    lidt [null_idtr]
    int3
.hang:
    hlt
    jmp .hang

; acpi_poweroff: QEMU/Incus q35 PM1a_CNT (SLP_TYP=0 for S5 on QEMU, SLP_EN)
; Uses the well-known QEMU ICH9 port 0x604; good enough for VMs.
acpi_poweroff:
    cli
    mov dx, 0x604
    mov ax, 0x2000
    out dx, ax
.hang:
    hlt
    jmp .hang

section .data
align 8
null_idtr:          dq 0, 0
acpi_reset_addr:    dq 0
acpi_reset_space:   db 0
acpi_reset_value:   db 0

section .bss
alignb 8
cpu_count:          resq 1
cpu_apic_ids:       resd MAX_CPUS
lapic_phys:         resq 1
ioapic_phys:        resq 1
ioapic_gsi_base:    resq 1
irq_override_gsi:   resd 16
irq_override_flags: resw 16
pm_timer_port:      resq 1
pm_timer_bits:      resq 1
pci_ecam_base:      resq 1
pci_bus_start:      resq 1
pci_bus_end:        resq 1

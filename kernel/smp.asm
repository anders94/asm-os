; =============================================================================
; smp.asm - application processor bring-up (INIT-SIPI-SIPI)
;
; The trampoline is copied to a low page (allocated by the loader below
; 1 MiB). It goes straight from real mode to long mode using a copy of the
; kernel PML4 that lives in the second low page (so CR3 fits in 32 bits) and
; still contains the identity mapping, then jumps to ap_entry at its high
; address with rdi = percpu pointer and rsp = boot/idle stack.
; =============================================================================
AP_STACK_SIZE       equ 16384

section .text

; smp_init (BSP): start every other CPU listed in the MADT
smp_init:
    PUSH_CALLEE
    mov rax, [boot_info]
    mov r12, [rax + bootinfo.trampoline]    ; phys
    mov r13, r12
    P2V r13                                 ; virt

    ; copy trampoline code
    mov rdi, r13
    lea rsi, [tramp_start]
    mov ecx, tramp_end - tramp_start
    rep movsb

    ; low PML4 copy at page 2
    lea rdi, [r13 + 0x1000]
    mov rsi, [kernel_pml4]
    mov ecx, 512
    rep movsq
    mov rax, [identity_pml4e]
    mov [r13 + 0x1000], rax

    ; patch addresses
    lea rax, [r12 + 0x1000]
    mov [r13 + (tr_cr3 - tramp_start)], eax
    lea rax, [r12 + (tr_gdt - tramp_start)]
    mov [r13 + (tr_gdt_base - tramp_start)], eax
    lea rax, [r12 + (tr_lm64 - tramp_start)]
    mov [r13 + (tr_jmp_off - tramp_start)], eax
    lea rax, [ap_entry]
    mov [r13 + (tr_entry - tramp_start)], rax

    mov qword [cpus_online], 1
    mov r14d, 1                     ; next logical CPU index
    xor ebx, ebx                    ; MADT index
.next_cpu:
    cmp rbx, [cpu_count]
    jae .done
    mov ecx, [cpu_apic_ids + rbx*4]
    cmp ecx, [bsp_apic_id]
    je .skip
    cmp r14d, MAX_CPUS
    jae .done
    mov r15d, ecx                   ; apic id

    mov edi, r14d
    call cpu_setup_percpu
    mov [rax + percpu.apic_id], r15
    mov [r13 + (tr_percpu - tramp_start)], rax
    mov rax, r14
    inc rax
    imul rax, rax, AP_STACK_SIZE
    lea rax, [ap_stacks + rax]
    mov [r13 + (tr_stack - tramp_start)], rax
    mov qword [ap_started], 0
    mfence

    ; INIT, wait 10 ms, SIPI, 200 us, SIPI
    mov edi, r15d
    mov esi, 0x4500
    call lapic_send_ipi
    mov edi, 10000
    call pm_delay_us
    mov rbp, r12
    shr rbp, 12                     ; SIPI vector = page number
    mov edi, r15d
    mov esi, 0x4600
    or esi, ebp
    call lapic_send_ipi
    mov edi, 200
    call pm_delay_us
    cmp qword [ap_started], 0
    jne .started
    mov edi, r15d
    mov esi, 0x4600
    or esi, ebp
    call lapic_send_ipi

    ; wait up to ~200 ms for the AP to check in
    mov ebp, 2000
.wait:
    cmp qword [ap_started], 0
    jne .started
    mov edi, 100
    call pm_delay_us
    dec ebp
    jnz .wait
    KLOG `smp: cpu with APIC id %u did not start\n`, r15
    jmp .skip
.started:
    inc r14d
.skip:
    inc rbx
    jmp .next_cpu
.done:
    KLOG `smp: %u CPUs online\n`, [cpus_online]
    POP_CALLEE
    ret

; ap_entry: rdi = percpu pointer, rsp = boot stack (high addresses)
ap_entry:
    mov rax, [kernel_pml4_phys]
    mov cr3, rax
    mov rbx, rdi
    call cpu_load_percpu
    call lapic_init_local
    call lapic_id
    mov [gs:percpu.apic_id], rax
    call sched_init_cpu
    mov qword [gs:percpu.online], 1
    lock inc qword [cpus_online]
    KLOG `smp: cpu %u (APIC id %u) online\n`, [gs:percpu.id], [gs:percpu.apic_id]
    mov qword [ap_started], 1
    call lapic_timer_start
    jmp idle_loop

; smp_halt_others: NMI every other CPU (used by panic)
smp_halt_others:
    mov byte [panicking], 1
    cmp qword [cpus_online], 1
    jbe .out
    cmp byte [percpu_ready], 0
    je .out
    xor edi, edi
    mov esi, 0xC0400                ; NMI, all excluding self
    call lapic_send_ipi
.out:
    ret

; -----------------------------------------------------------------------------
; trampoline (copied to low memory; position independent)
; -----------------------------------------------------------------------------
section .rodata
align 16
bits 16
tramp_start:
    cli
    cld
    mov ax, cs
    mov ds, ax
    mov eax, cr4
    or eax, 1 << 5                  ; PAE
    mov cr4, eax
    mov eax, [tr_cr3 - tramp_start]
    mov cr3, eax
    mov ecx, 0xC0000080             ; EFER
    rdmsr
    or eax, 1 << 8                  ; LME
    wrmsr
    o32 lgdt [tr_gdtr - tramp_start]
    mov eax, cr0
    or eax, 0x80000001              ; PG | PE
    mov cr0, eax
    db 0x66, 0xEA                   ; jmp far dword
tr_jmp_off:
    dd 0
    dw SEL_KCODE
bits 64
tr_lm64:
    mov ax, SEL_KDATA
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov rsp, [rel tr_stack]
    mov rdi, [rel tr_percpu]
    mov rax, [rel tr_entry]
    jmp rax
align 8
tr_gdt:
    dq 0
    dq 0x00AF9A000000FFFF
    dq 0x00CF92000000FFFF
tr_gdtr:
    dw 23
tr_gdt_base:
    dd 0
align 8
tr_cr3:     dq 0
tr_stack:   dq 0
tr_entry:   dq 0
tr_percpu:  dq 0
tramp_end:

section .data
align 8
cpus_online:    dq 1
ap_started:     dq 0
panicking:      db 0

section .bss
alignb 16
ap_stacks:      resb AP_STACK_SIZE * (MAX_CPUS + 1)

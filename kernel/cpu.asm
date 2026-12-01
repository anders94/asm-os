; =============================================================================
; cpu.asm - per-CPU GDT/TSS, shared IDT, interrupt entry and dispatch,
;           exception reporting
; =============================================================================
IST_STACK_SIZE      equ 4096
NUM_IST             equ 3           ; 1 = #DF, 2 = NMI, 3 = #MC

section .text

; cpu_setup_percpu(rdi = cpu index) -> rax = percpu pointer
; Fills GDT + TSS of the CPU's percpu struct (does not load them).
cpu_setup_percpu:
    push rbx
    mov rbx, rdi
    imul rax, rdi, PERCPU_SIZE
    lea rax, [percpu_area + rax]
    mov [rax + percpu.self], rax
    mov [rax + percpu.id], rbx

    ; GDT
    mov qword [rax + percpu.gdt + 0], 0
    mov rcx, 0x00AF9A000000FFFF
    mov [rax + percpu.gdt + 8], rcx
    mov rcx, 0x00CF92000000FFFF
    mov [rax + percpu.gdt + 16], rcx

    ; TSS descriptor (16 bytes) for percpu.tss
    lea rdx, [rax + percpu.tss]
    mov rcx, rdx
    and rcx, 0xFFFF
    shl rcx, 16
    or rcx, 103                     ; limit
    mov r8, rdx
    shr r8, 16
    and r8, 0xFF
    shl r8, 32
    or rcx, r8                      ; base 23:16
    mov r8, 0x89                    ; present, type = available 64-bit TSS
    shl r8, 40
    or rcx, r8
    mov r8, rdx
    shr r8, 24
    and r8, 0xFF
    shl r8, 56
    or rcx, r8                      ; base 31:24
    mov [rax + percpu.gdt + 24], rcx
    mov rcx, rdx
    shr rcx, 32
    mov [rax + percpu.gdt + 32], rcx

    ; GDTR
    mov word [rax + percpu.gdtr], 5*8 - 1
    lea rcx, [rax + percpu.gdt]
    mov [rax + percpu.gdtr + 2], rcx

    ; TSS IST pointers: ist_stacks + (cpu*NUM_IST + i + 1) * IST_STACK_SIZE
    mov word [rax + percpu.tss + 102], 104      ; no I/O bitmap
    imul rcx, rbx, NUM_IST * IST_STACK_SIZE
    lea rcx, [ist_stacks + rcx]
    add rcx, IST_STACK_SIZE
    mov [rax + percpu.tss + 36], rcx            ; IST1
    add rcx, IST_STACK_SIZE
    mov [rax + percpu.tss + 44], rcx            ; IST2
    add rcx, IST_STACK_SIZE
    mov [rax + percpu.tss + 52], rcx            ; IST3
    pop rbx
    ret

; cpu_load_percpu(rdi = percpu pointer): load GDT, segments, TSS, IDT,
; set GS base. Must run on the CPU being set up.
cpu_load_percpu:
    lgdt [rdi + percpu.gdtr]
    ; reload CS via far return
    push SEL_KCODE
    lea rax, [.reloaded]
    push rax
    retfq
.reloaded:
    mov ax, SEL_KDATA
    mov ds, ax
    mov es, ax
    mov ss, ax
    xor eax, eax
    mov fs, ax
    mov gs, ax
    mov ax, SEL_TSS
    ltr ax
    lidt [idtr]
    ; GS base (MSR 0xC0000101) = percpu
    mov ecx, 0xC0000101
    mov rax, rdi
    mov rdx, rdi
    shr rdx, 32
    wrmsr
    ret

; idt_init: build the shared IDT from the isr stub table
idt_init:
    xor ecx, ecx
.loop:
    mov rax, [isr_stub_table + rcx*8]
    mov rdx, rcx
    shl rdx, 4
    lea rdi, [idt + rdx]
    ; offset 15:0 | selector
    mov r8, rax
    and r8, 0xFFFF
    mov r9, SEL_KCODE
    shl r9, 16
    or r8, r9
    ; IST index
    xor r9d, r9d
    cmp ecx, 8
    jne .not_df
    mov r9d, 1
.not_df:
    cmp ecx, 2
    jne .not_nmi
    mov r9d, 2
.not_nmi:
    cmp ecx, 18
    jne .not_mc
    mov r9d, 3
.not_mc:
    shl r9, 32
    or r8, r9
    mov r9, 0x8E                    ; present, DPL0, 64-bit interrupt gate
    shl r9, 40
    or r8, r9
    mov r9, rax
    shr r9, 16
    and r9, 0xFFFF
    shl r9, 48
    or r8, r9
    mov [rdi], r8
    mov r9, rax
    shr r9, 32
    mov [rdi + 8], r9
    inc ecx
    cmp ecx, 256
    jb .loop
    mov word [idtr], 256*16 - 1
    lea rax, [idt]
    mov [idtr + 2], rax
    ret

; irq_register(rdi = vector, rsi = handler, rdx = arg)
; handler is called as handler(rdi = arg, rsi = frame) with interrupts off.
irq_register:
    shl rdi, 4
    lea rax, [irq_table + rdi]
    mov [rax + 8], rdx
    mov [rax], rsi
    ret

; irq_alloc_vector() -> rax = free vector in the MSI range, 0 if none
irq_alloc_vector:
    mov eax, 1
    lock xadd [next_msi_vector], eax
    add eax, VEC_MSI_BASE
    cmp eax, VEC_MSI_BASE + 0x30
    jb .ok
    xor eax, eax
.ok:
    ret

; -----------------------------------------------------------------------------
; interrupt entry stubs
; -----------------------------------------------------------------------------
%macro ISR_NOERR 1
isr_stub_%1:
    push 0
    push %1
    jmp isr_common
%endmacro
%macro ISR_ERR 1
isr_stub_%1:
    push %1
    jmp isr_common
%endmacro

%assign v 0
%rep 256
    %if v = 8 || v = 10 || v = 11 || v = 12 || v = 13 || v = 14 || v = 17 || v = 21 || v = 29 || v = 30
        ISR_ERR v
    %else
        ISR_NOERR v
    %endif
    %assign v v+1
%endrep

isr_common:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push rbp
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    push r14
    push r15
    cld
    mov rdi, rsp
    call interrupt_dispatch
    pop r15
    pop r14
    pop r13
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rbp
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    add rsp, 16
    iretq

; interrupt_dispatch(rdi = frame)
interrupt_dispatch:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, [rbx + IF_VEC]
    cmp r12, 2
    jne .not_nmi
    cmp byte [panicking], 0
    je .not_nmi
.stop:
    cli
    hlt
    jmp .stop
.not_nmi:
    cmp r12, 32
    jb exception_handler            ; never returns

    cmp r12, VEC_SPURIOUS
    je .out                         ; no EOI for spurious

    inc qword [gs:percpu.irq_nest]
    mov rax, r12
    shl rax, 4
    lea rax, [irq_table + rax]
    mov rcx, [rax]
    test rcx, rcx
    jz .unhandled
    mov rdi, [rax + 8]
    mov rsi, rbx
    call rcx
.eoi:
    call lapic_eoi
    dec qword [gs:percpu.irq_nest]
    ; preemption point
    call sched_irq_exit
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret
.unhandled:
    cmp r12, 0x30                   ; legacy PIC range: ignore silently
    jb .eoi
    KLOG `cpu: unhandled interrupt vector %x\n`, r12
    jmp .eoi

; exception_handler: rbx = frame, r12 = vector. Prints state and panics.
exception_handler:
    mov qword [console_lock], 0
    mov rax, cr2
    mov r8, cr3
    xor ecx, ecx
    cmp byte [percpu_ready], 0
    je .nocpu
    mov rcx, [gs:percpu.id]
.nocpu:
    mov rdx, r12
    cmp rdx, 31
    jbe .named
    mov rdx, 31
.named:
    mov rdx, [exc_names + rdx*8]
    KLOG `\n!!! EXCEPTION %u (%s) on cpu %u\n`, r12, rdx, rcx
    KLOG `    err=%x  rip=%p  cs=%x  rflags=%x\n`, [rbx + IF_ERR], [rbx + IF_RIP], [rbx + IF_CS], [rbx + IF_RFL]
    KLOG `    rsp=%p  cr2=%p  cr3=%p\n`, [rbx + IF_RSP], rax, r8
    KLOG `    rax=%p rbx=%p rcx=%p rdx=%p\n`, [rbx + IF_RAX], [rbx + IF_RBX], [rbx + IF_RCX], [rbx + IF_RDX]
    KLOG `    rsi=%p rdi=%p rbp=%p r8 =%p\n`, [rbx + IF_RSI], [rbx + IF_RDI], [rbx + IF_RBP], [rbx + IF_R8]
    KLOG `    r9 =%p r10=%p r11=%p r12=%p\n`, [rbx + IF_R9], [rbx + IF_R10], [rbx + IF_R11], [rbx + IF_R12]
    KLOG `    r13=%p r14=%p r15=%p\n`, [rbx + IF_R13], [rbx + IF_R14], [rbx + IF_R15]
    ; dump a few stack words (likely return addresses)
    mov r12, [rbx + IF_RSP]
    KLOG `    stack: %p %p %p %p\n`, [r12], [r12 + 8], [r12 + 16], [r12 + 24]
    KLOG `           %p %p %p %p\n`, [r12 + 32], [r12 + 40], [r12 + 48], [r12 + 56]
    cmp byte [percpu_ready], 0
    je .nothread
    mov rax, [gs:percpu.current]
    test rax, rax
    jz .nothread
    lea rcx, [rax + thread.name]
    KLOG `    thread %u (%s)\n`, [rax + thread.id], rcx
.nothread:
    PANIC "unhandled CPU exception"

section .rodata
align 8
isr_stub_table:
%assign v 0
%rep 256
    dq isr_stub_ %+ v
    %assign v v+1
%endrep

exc_names:
    dq e0, e1, e2, e3, e4, e5, e6, e7, e8, e9, e10, e11, e12, e13, e14, e15
    dq e16, e17, e18, e19, e20, e21, e15, e15, e15, e15, e15, e15, e15, e15, e15, e15
e0:  db "divide error", 0
e1:  db "debug", 0
e2:  db "NMI", 0
e3:  db "breakpoint", 0
e4:  db "overflow", 0
e5:  db "bound range", 0
e6:  db "invalid opcode", 0
e7:  db "device not available", 0
e8:  db "double fault", 0
e9:  db "coprocessor overrun", 0
e10: db "invalid TSS", 0
e11: db "segment not present", 0
e12: db "stack fault", 0
e13: db "general protection", 0
e14: db "page fault", 0
e15: db "reserved", 0
e16: db "x87 FP", 0
e17: db "alignment check", 0
e18: db "machine check", 0
e19: db "SIMD FP", 0
e20: db "virtualization", 0
e21: db "control protection", 0

section .data
next_msi_vector:    dd 0
percpu_ready:       db 0

section .bss
alignb 4096
percpu_area:    resb PERCPU_SIZE * MAX_CPUS
alignb 4096
ist_stacks:     resb IST_STACK_SIZE * NUM_IST * MAX_CPUS
alignb 16
idt:            resb 256 * 16
idtr:           resb 16
irq_table:      resq 2 * 256        ; (handler, arg) per vector

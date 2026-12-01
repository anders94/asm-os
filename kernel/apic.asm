; =============================================================================
; apic.asm - local APIC (x2APIC or xAPIC), IOAPIC, ACPI PM timer, LAPIC timer
; =============================================================================
LAPIC_ID            equ 0x20
LAPIC_TPR           equ 0x80
LAPIC_EOI           equ 0xB0
LAPIC_SVR           equ 0xF0
LAPIC_ESR           equ 0x280
LAPIC_ICR_LO        equ 0x300
LAPIC_ICR_HI        equ 0x310
LAPIC_LVT_TIMER     equ 0x320
LAPIC_LVT_LINT0     equ 0x350
LAPIC_LVT_LINT1     equ 0x360
LAPIC_LVT_ERROR     equ 0x370
LAPIC_TIMER_INIT    equ 0x380
LAPIC_TIMER_CUR     equ 0x390
LAPIC_TIMER_DIV     equ 0x3E0

PM_TIMER_HZ         equ 3579545
TIMER_HZ            equ 100         ; scheduler tick rate
MS_PER_TICK         equ 1000 / TIMER_HZ

section .text

; pic_disable: remap the 8259s to 0x20-0x2F and mask everything
pic_disable:
    mov al, 0x11
    out 0x20, al
    out 0xA0, al
    mov al, 0x20
    out 0x21, al
    mov al, 0x28
    out 0xA1, al
    mov al, 4
    out 0x21, al
    mov al, 2
    out 0xA1, al
    mov al, 1
    out 0x21, al
    out 0xA1, al
    mov al, 0xFF
    out 0x21, al
    out 0xA1, al
    ret

; lapic_read(edi = reg) -> eax
lapic_read:
    cmp byte [x2apic_mode], 0
    je .mmio
    mov ecx, edi
    shr ecx, 4
    add ecx, 0x800
    rdmsr
    ret
.mmio:
    mov rax, [lapic_base]
    mov eax, [rax + rdi]
    ret

; lapic_write(edi = reg, esi = value)
lapic_write:
    cmp byte [x2apic_mode], 0
    je .mmio
    mov ecx, edi
    shr ecx, 4
    add ecx, 0x800
    mov eax, esi
    xor edx, edx
    wrmsr
    ret
.mmio:
    mov rax, [lapic_base]
    mov [rax + rdi], esi
    ret

; lapic_eoi
lapic_eoi:
    mov edi, LAPIC_EOI
    xor esi, esi
    jmp lapic_write

; lapic_id() -> eax = this CPU's APIC id
lapic_id:
    mov edi, LAPIC_ID
    call lapic_read
    cmp byte [x2apic_mode], 0
    jne .out
    shr eax, 24
.out:
    ret

; lapic_global_init (BSP, once): choose mode, map MMIO if needed
lapic_global_init:
    push rbx
    mov eax, 1
    cpuid
    test ecx, 1 << 21
    jz .xapic
    mov byte [x2apic_mode], 1
    LSTR rdi, `apic: using x2APIC\n`
    call kputs
    pop rbx
    ret
.xapic:
    mov rdi, [lapic_phys]
    mov esi, 4096
    call vmm_map_mmio
    mov [lapic_base], rax
    LSTR rdi, `apic: using xAPIC (MMIO)\n`
    call kputs
    pop rbx
    ret

; lapic_init_local: enable the LAPIC on the calling CPU
lapic_init_local:
    mov ecx, 0x1B                   ; IA32_APIC_BASE
    rdmsr
    or eax, 1 << 11
    cmp byte [x2apic_mode], 0
    je .noext
    or eax, 1 << 10
.noext:
    wrmsr
    mov edi, LAPIC_TPR
    xor esi, esi
    call lapic_write
    mov edi, LAPIC_LVT_LINT0
    mov esi, 0x10000                ; masked
    call lapic_write
    mov edi, LAPIC_LVT_ERROR
    mov esi, 0x10000
    call lapic_write
    mov edi, LAPIC_SVR
    mov esi, 0x100 | VEC_SPURIOUS
    call lapic_write
    call lapic_eoi
    ret

; lapic_send_ipi(edi = destination APIC id, esi = ICR low dword)
lapic_send_ipi:
    cmp byte [x2apic_mode], 0
    je .mmio
    mov edx, edi
    mov eax, esi
    mov ecx, 0x830
    wrmsr
    ret
.mmio:
    mov rax, [lapic_base]
    shl edi, 24
    mov [rax + LAPIC_ICR_HI], edi
    mov [rax + LAPIC_ICR_LO], esi
.wait:
    pause
    test dword [rax + LAPIC_ICR_LO], 1 << 12
    jnz .wait
    ret

; -----------------------------------------------------------------------------
; ACPI PM timer
; -----------------------------------------------------------------------------

; pm_timer_read() -> eax
pm_timer_read:
    mov rdx, [pm_timer_port]
    in eax, dx
    cmp dword [pm_timer_bits], 32
    je .out
    and eax, 0xFFFFFF
.out:
    ret

; pm_delay_us(rdi = microseconds): busy wait
pm_delay_us:
    push rbx
    push r12
    push r13
    ; ticks = us * 3579545 / 1000000
    mov rax, rdi
    mov rcx, PM_TIMER_HZ
    mul rcx
    mov rcx, 1000000
    div rcx
    mov r12, rax                    ; ticks to wait
    mov r13d, 0xFFFFFF
    cmp dword [pm_timer_bits], 32
    jne .m24
    mov r13d, 0xFFFFFFFF
.m24:
    call pm_timer_read
    mov ebx, eax                    ; last
.loop:
    test r12, r12
    jle .done
    pause
    call pm_timer_read
    mov ecx, eax
    sub eax, ebx
    and eax, r13d
    sub r12, rax
    mov ebx, ecx
    jmp .loop
.done:
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; LAPIC timer
; -----------------------------------------------------------------------------

; lapic_timer_calibrate (BSP): count LAPIC ticks (div 16) in 10 ms
lapic_timer_calibrate:
    cmp qword [pm_timer_port], 0
    jne .ok
    PANIC "no ACPI PM timer"
.ok:
    mov edi, LAPIC_TIMER_DIV
    mov esi, 3
    call lapic_write
    mov edi, LAPIC_LVT_TIMER
    mov esi, 0x10000
    call lapic_write
    mov edi, LAPIC_TIMER_INIT
    mov esi, 0xFFFFFFFF
    call lapic_write
    mov edi, 10000
    call pm_delay_us
    mov edi, LAPIC_TIMER_CUR
    call lapic_read
    mov ecx, 0xFFFFFFFF
    sub ecx, eax
    ; scale to one tick period (10 ms at 100 Hz)
    mov eax, ecx
    mov [lapic_timer_count], eax
    imul rax, rax, 100 * 16         ; LAPIC bus frequency estimate
    xor edx, edx
    mov ecx, 1000000
    div rcx
    KLOG `apic: timer %u MHz bus\n`, rax
    ret

; lapic_timer_start: periodic TIMER_HZ interrupts on this CPU
lapic_timer_start:
    mov edi, LAPIC_TIMER_DIV
    mov esi, 3
    call lapic_write
    mov edi, LAPIC_LVT_TIMER
    mov esi, 0x20000 | VEC_TIMER    ; periodic
    call lapic_write
    mov edi, LAPIC_TIMER_INIT
    mov esi, [lapic_timer_count]
    call lapic_write
    ret

; timer_irq(rdi = arg, rsi = frame)
timer_irq:
    inc qword [gs:percpu.ticks]
    cmp qword [gs:percpu.id], 0
    jne .notbsp
    lock inc qword [ticks]
    call sched_timer_tick           ; wake expired sleepers
.notbsp:
    mov rax, [gs:percpu.slice]
    test rax, rax
    jz .out
    dec qword [gs:percpu.slice]
.out:
    ret

; ipi_irq: reschedule / wakeup IPI - nothing to do, exit path reschedules
ipi_irq:
    ret

; uptime_ms() -> rax
uptime_ms:
    mov rax, [ticks]
    imul rax, rax, MS_PER_TICK
    ret

; -----------------------------------------------------------------------------
; IOAPIC
; -----------------------------------------------------------------------------

; ioapic_read(edi = reg) -> eax
ioapic_read:
    mov rax, [ioapic_base]
    mov [rax], edi
    mov eax, [rax + 0x10]
    ret

; ioapic_write(edi = reg, esi = value)
ioapic_write:
    mov rax, [ioapic_base]
    mov [rax], edi
    mov [rax + 0x10], esi
    ret

; ioapic_init: map and mask all inputs
ioapic_init:
    push rbx
    mov rdi, [ioapic_phys]
    test rdi, rdi
    jz .none
    mov esi, 4096
    call vmm_map_mmio
    mov [ioapic_base], rax
    mov edi, 1
    call ioapic_read
    shr eax, 16
    and eax, 0xFF
    inc eax
    mov [ioapic_nredir], eax
    xor ebx, ebx
.mask:
    lea edi, [0x10 + rbx*2]
    mov esi, 0x10000
    call ioapic_write
    lea edi, [0x11 + rbx*2]
    xor esi, esi
    call ioapic_write
    inc ebx
    cmp ebx, [ioapic_nredir]
    jb .mask
.none:
    pop rbx
    ret

; ioapic_route_isa(edi = ISA irq, esi = vector): route to the BSP
ioapic_route_isa:
    push rbx
    push r12
    mov ebx, edi
    mov r12d, esi
    mov eax, [irq_override_gsi + rbx*4]
    sub rax, [ioapic_gsi_base]
    mov ecx, r12d                   ; low dword
    movzx edx, word [irq_override_flags + rbx*2]
    mov r8d, edx
    and r8d, 3
    cmp r8d, 3
    jne .high
    or ecx, 1 << 13                 ; active low
.high:
    shr edx, 2
    and edx, 3
    cmp edx, 3
    jne .edge
    or ecx, 1 << 15                 ; level triggered
.edge:
    mov ebx, eax                    ; redir index
    push rcx
    lea edi, [0x11 + rbx*2]
    mov esi, [bsp_apic_id]
    shl esi, 24
    call ioapic_write
    pop rcx
    lea edi, [0x10 + rbx*2]
    mov esi, ecx
    call ioapic_write
    pop r12
    pop rbx
    ret

section .bss
alignb 8
lapic_base:         resq 1
ioapic_base:        resq 1
ioapic_nredir:      resd 1
lapic_timer_count:  resd 1
bsp_apic_id:        resd 1
x2apic_mode:        resb 1
alignb 8
ticks:              resq 1

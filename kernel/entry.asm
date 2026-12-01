; =============================================================================
; entry.asm - kernel entry point (BSP), called by the UEFI loader
;   rdi = boot_info (direct-map virtual address)
;   interrupts disabled, loader page tables active
; =============================================================================
BSP_STACK_SIZE      equ 16384

section .text
global kernel_entry
kernel_entry:
    lea rsp, [bsp_stack + BSP_STACK_SIZE]
    mov [boot_info], rdi
    call serial_init
    LSTR rdi, `\n\n=== asm-os ===\n`
    call kputs

    call vmm_init
    call idt_init
    xor edi, edi
    call cpu_setup_percpu
    mov rdi, rax
    call cpu_load_percpu
    mov byte [percpu_ready], 1

    call pmm_init
    mov rax, [pmm_free_pages]
    shr rax, 8                      ; pages -> MiB
    mov rcx, [boot_info]
    KLOG `mem: %u MiB free, kernel at phys %x\n`, rax, [rcx + bootinfo.kernel_phys]
    call acpi_init
    call pic_disable
    call lapic_global_init
    call lapic_init_local
    call lapic_id
    mov [bsp_apic_id], eax
    mov [gs:percpu.apic_id], rax
    mov qword [gs:percpu.online], 1

    mov edi, VEC_TIMER
    lea rsi, [timer_irq]
    xor edx, edx
    call irq_register
    mov edi, VEC_IPI_RESCHED
    lea rsi, [ipi_irq]
    xor edx, edx
    call irq_register
    mov edi, VEC_SERIAL
    lea rsi, [serial_irq]
    xor edx, edx
    call irq_register

    call lapic_timer_calibrate
    call ioapic_init
    mov edi, 4                      ; COM1
    mov esi, VEC_SERIAL
    call ioapic_route_isa
    call serial_enable_rx_irq

    call sched_init_cpu
    call smp_init
    mov byte [sched_running], 1

    lea rdi, [kmain]
    xor esi, esi
    LSTR rdx, "kmain"
    call thread_create

    call lapic_timer_start
    jmp idle_loop

; kmain: runs as a normal thread once the scheduler is up
kmain:
    push rbx
    call kmain_init                 ; drivers, filesystems, network
    LSTR rdi, `\nasm-os ready. Type 'help' for commands.\n`
    call kputs
    call shell_main
    pop rbx
    ret

section .bss
alignb 16
bsp_stack:  resb BSP_STACK_SIZE
boot_info:  resq 1

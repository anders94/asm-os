; =============================================================================
; shell.asm - interactive command shell on the serial console
; =============================================================================
SHELL_LINE          equ 256
SHELL_MAXARGS       equ 16

; CMD name, handler, help-text   (in .rodata command table)
%macro CMD 3
    [section .rodata]
    %%n: db %1, 0
    %%h: db %3, 0
    [section .cmdtab]
    dq %%n, %2, %%h
    __?SECT?__
%endmacro

section .text

; readline(rdi = buf, rsi = size) -> rax = length (buffer NUL-terminated)
readline:
    PUSH_CALLEE
    mov rbx, rdi
    lea r12, [rsi - 1]              ; max chars
    xor r13d, r13d                  ; length
.loop:
    call serial_getc
    cmp al, 0x1B                    ; ESC: swallow "[X" sequences
    je .esc
    cmp al, 13
    je .done
    cmp al, 10
    je .done
    cmp al, 3                       ; Ctrl-C
    je .cancel
    cmp al, 0x7F
    je .bs
    cmp al, 8
    je .bs
    cmp al, 0x15                    ; Ctrl-U: kill line
    je .kill
    cmp al, 0x20
    jb .loop
    cmp al, 0x7E
    ja .loop
    cmp r13, r12
    jae .loop
    mov [rbx + r13], al
    inc r13
    movzx edi, al
    call kputc
    jmp .loop
.bs:
    test r13, r13
    jz .loop
    dec r13
    LSTR rdi, `\b \b`
    call kputs
    jmp .loop
.kill:
    test r13, r13
    jz .loop
    dec r13
    LSTR rdi, `\b \b`
    call kputs
    jmp .kill
.esc:
    call serial_getc
    cmp al, '['
    jne .loop
    call serial_getc
    jmp .loop
.cancel:
    LSTR rdi, `^C`
    call kputs
    xor r13d, r13d
.done:
    mov byte [rbx + r13], 0
    mov edi, 10
    call kputc
    mov rax, r13
    POP_CALLEE
    ret

; tokenize(rdi = line, rsi = argv array) -> rax = argc
; Splits on spaces in place; "double quotes" group words.
tokenize:
    xor eax, eax
.skip:
    mov cl, [rdi]
    test cl, cl
    jz .out
    cmp cl, ' '
    jne .start
    inc rdi
    jmp .skip
.start:
    cmp eax, SHELL_MAXARGS
    jae .out
    cmp cl, '"'
    je .quoted
    mov [rsi + rax*8], rdi
    inc eax
.word:
    mov cl, [rdi]
    test cl, cl
    jz .out
    cmp cl, ' '
    je .endword
    inc rdi
    jmp .word
.endword:
    mov byte [rdi], 0
    inc rdi
    jmp .skip
.quoted:
    inc rdi
    mov [rsi + rax*8], rdi
    inc eax
.q:
    mov cl, [rdi]
    test cl, cl
    jz .out
    cmp cl, '"'
    je .endword
    inc rdi
    jmp .q
.out:
    ret

; shell_main: read-eval loop (never returns)
shell_main:
    PUSH_CALLEE
    sub rsp, 8
.prompt:
    mov rax, [gs:percpu.current]
    mov rdi, [rax + thread.cwd]
    lea rsi, [shell_cwd_path]
    mov edx, 256
    call vfs_getcwd
    LSTR rdi, `asm-os:%s> `
    lea rsi, [shell_cwd_path]
    call kprintf
    lea rdi, [shell_line]
    mov esi, SHELL_LINE
    call readline
    lea rdi, [shell_line]
    lea rsi, [shell_argv]
    call tokenize
    test eax, eax
    jz .prompt
    mov r12, rax                    ; argc
    ; look up command
    lea rbx, [cmdtab_start]
.find:
    lea rax, [cmdtab_end]
    cmp rbx, rax
    jae .unknown
    mov rdi, [rbx]
    mov rsi, [shell_argv]
    call strcmp
    test eax, eax
    jz .run
    add rbx, 24
    jmp .find
.run:
    mov rdi, r12
    lea rsi, [shell_argv]
    call [rbx + 8]
    jmp .prompt
.unknown:
    LSTR rdi, `unknown command: %s (try 'help')\n`
    mov rsi, [shell_argv]
    call kprintf
    jmp .prompt

; -----------------------------------------------------------------------------
; built-in commands: handler(rdi = argc, rsi = argv)
; -----------------------------------------------------------------------------
CMD "help", cmd_help, "list commands"
cmd_help:
    push rbx
    lea rbx, [cmdtab_start]
.l:
    lea rax, [cmdtab_end]
    cmp rbx, rax
    jae .out
    LSTR rdi, `  %-10s %s\n`
    mov rsi, [rbx]
    mov rdx, [rbx + 16]
    call kprintf
    add rbx, 24
    jmp .l
.out:
    pop rbx
    ret

CMD "echo", cmd_echo, "echo arguments"
cmd_echo:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov ebx, 1
.l:
    cmp rbx, r12
    jae .done
    LSTR rdi, "%s "
    mov rsi, [r13 + rbx*8]
    call kprintf
    inc rbx
    jmp .l
.done:
    mov edi, 10
    call kputc
    pop r13
    pop r12
    pop rbx
    ret

CMD "mem", cmd_mem, "memory usage"
cmd_mem:
    mov rax, [pmm_total_free]
    shl rax, 2                      ; KiB
    mov rcx, [pmm_free_pages]
    shl rcx, 2
    mov rdx, [heap_used]
    shr rdx, 10
    KLOG `physical: %u KiB usable, %u KiB free; heap: %u KiB in use\n`, rax, rcx, rdx
    ret

CMD "uptime", cmd_uptime, "time since boot"
cmd_uptime:
    call uptime_ms
    xor edx, edx
    mov ecx, 1000
    div rcx
    KLOG `up %u.%03u s, %u ticks\n`, rax, rdx, [ticks]
    ret

CMD "cpus", cmd_cpus, "list CPUs"
cmd_cpus:
    push rbx
    push r12
    xor ebx, ebx
    KLOG `cpu  apic  ticks      switches   running\n`
.l:
    cmp rbx, MAX_CPUS
    jae .out
    imul r12, rbx, PERCPU_SIZE
    lea r12, [percpu_area + r12]
    cmp qword [r12 + percpu.online], 0
    je .next
    mov rax, [r12 + percpu.current]
    lea rax, [rax + thread.name]
    KLOG `%-4u %-5u %-10u %-10u %s\n`, rbx, [r12 + percpu.apic_id], [r12 + percpu.ticks], [r12 + percpu.switches], rax
.next:
    inc rbx
    jmp .l
.out:
    pop r12
    pop rbx
    ret

CMD "ps", cmd_ps, "list threads"
cmd_ps:
    push rbx
    push r12
    KLOG `tid  state     cpu  runs      name\n`
    lea rdi, [sched_lock]
    call spin_lock_irqsave
    mov r12, rax
    mov rbx, [all_threads]
.l:
    test rbx, rbx
    jz .out
    mov rax, [rbx + thread.state]
    mov rax, [state_names + rax*8]
    lea rcx, [rbx + thread.name]
    KLOG `%-4u %-9s %-4u %-9u %s\n`, [rbx + thread.id], rax, [rbx + thread.cpu], [rbx + thread.runs], rcx
    mov rbx, [rbx + thread.all_next]
    jmp .l
.out:
    lea rdi, [sched_lock]
    mov rsi, r12
    call spin_unlock_irqrestore
    pop r12
    pop rbx
    ret

CMD "reboot", cmd_reboot, "reset the machine"
cmd_reboot:
    call fs_sync_all
    jmp acpi_reboot

CMD "poweroff", cmd_poweroff, "sync and power off"
cmd_poweroff:
    call fs_sync_all
    LSTR rdi, `powering off\n`
    call kputs
    jmp acpi_poweroff

CMD "sleep", cmd_sleep, "sleep <ms>"
cmd_sleep:
    cmp rdi, 2
    jb .usage
    mov rdi, [rsi + 8]
    call parse_uint
    jc .usage
    mov rdi, rax
    jmp thread_sleep_ms
.usage:
    LSTR rdi, `usage: sleep <ms>\n`
    jmp kputs

; smptest [threads] [iterations]: contended counter across all CPUs
SMPTEST_DEFAULT_ITER equ 200000
CMD "smptest", cmd_smptest, "SMP/scheduler stress: smptest [threads] [iters]"
cmd_smptest:
    PUSH_CALLEE
    mov r12, rdi
    mov r13, rsi
    mov qword [smp_nthreads], 8
    mov qword [smp_iters], SMPTEST_DEFAULT_ITER
    cmp r12, 2
    jb .args_done
    mov rdi, [r13 + 8]
    call parse_uint
    jc .args_done
    test rax, rax
    jz .args_done
    mov [smp_nthreads], rax
    cmp r12, 3
    jb .args_done
    mov rdi, [r13 + 16]
    call parse_uint
    jc .args_done
    mov [smp_iters], rax
.args_done:
    mov qword [smp_counter], 0
    mov qword [smp_done], 0
    lea rdi, [smp_hist]
    xor esi, esi
    mov edx, MAX_CPUS * 8
    call memset
    call uptime_ms
    mov r14, rax
    KLOG `smptest: %u threads x %u locked increments\n`, [smp_nthreads], [smp_iters]
    xor ebx, ebx
.spawn:
    cmp rbx, [smp_nthreads]
    jae .wait
    lea rdi, [smp_worker]
    mov rsi, rbx
    LSTR rdx, "smpworker"
    call thread_create
    inc rbx
    jmp .spawn
.wait:
    cli
    lea rdi, [smp_wq]
    call waitq_prepare
    mov rax, [smp_done]
    cmp rax, [smp_nthreads]
    jae .finished
    call schedule_wait
    sti
    jmp .wait
.finished:
    lea rdi, [smp_wq]
    call waitq_cancel
    sti
    call uptime_ms
    sub rax, r14
    mov rcx, [smp_nthreads]
    imul rcx, [smp_iters]
    KLOG `smptest: counter = %u (expected %u) in %u ms\n`, [smp_counter], rcx, rax
    mov rax, [smp_counter]
    cmp rax, rcx
    jne .bad
    LSTR rdi, `smptest: PASS\n`
    call kputs
    jmp .hist
.bad:
    LSTR rdi, `smptest: FAIL\n`
    call kputs
.hist:
    xor ebx, ebx
.h:
    cmp rbx, MAX_CPUS
    jae .out
    mov rax, [smp_hist + rbx*8]
    test rax, rax
    jz .hn
    KLOG `  cpu %u ran %u increments\n`, rbx, rax
.hn:
    inc rbx
    jmp .h
.out:
    POP_CALLEE
    ret

smp_worker:
    push rbx
    push r12
    push r13
    mov r12, [smp_iters]
.l:
    test r12, r12
    jz .done
    lea rdi, [smp_lock]
    call spin_lock_irqsave
    mov r13, rax
    inc qword [smp_counter]
    mov rcx, [gs:percpu.id]         ; read under lock so no migration
    inc qword [smp_hist + rcx*8]
    lea rdi, [smp_lock]
    mov rsi, r13
    call spin_unlock_irqrestore
    dec r12
    test r12, 0x3FFF
    jnz .l
    call thread_yield               ; encourage migration
    jmp .l
.done:
    lock inc qword [smp_done]
    lea rdi, [smp_wq]
    call waitq_wake_all
    pop r13
    pop r12
    pop rbx
    ret

section .rodata
align 8
state_names:    dq sn0, sn1, sn2, sn3, sn4
sn0: db "?", 0
sn1: db "running", 0
sn2: db "ready", 0
sn3: db "blocked", 0
sn4: db "dead", 0

section .data
align 8
smp_lock:       dq 0

section .bss
alignb 8
shell_line:     resb SHELL_LINE
shell_argv:     resq SHELL_MAXARGS
shell_cwd_path: resb 256
smp_counter:    resq 1
smp_done:       resq 1
smp_nthreads:   resq 1
smp_iters:      resq 1
smp_wq:         resq 2
smp_hist:       resq MAX_CPUS

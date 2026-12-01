; =============================================================================
; blk.asm - virtio-blk driver (synchronous requests, MSI-X completion with a
;           polling fallback)
; =============================================================================
VBLK_T_IN           equ 0
VBLK_T_OUT          equ 1
VBLK_T_FLUSH        equ 4
VBLK_F_FLUSH        equ 1 << 9

struc blkreq
    .type           resd 1
    .reserved       resd 1
    .sector         resq 1
    .status         resb 1
    .pad            resb 7
    .done           resq 1
endstruc

section .text

; blk_init -> CF=1 if no disk
blk_init:
    push rbx
    mov edi, VIRTIO_VENDOR
    mov esi, 0x1042
    call pci_find
    test rax, rax
    jnz .found
    mov edi, VIRTIO_VENDOR
    mov esi, 0x1001
    call pci_find
    test rax, rax
    jz .nodev
.found:
    mov rbx, rax
    lea rdi, [blk_vdev]
    mov rsi, rbx
    mov edx, VBLK_F_FLUSH
    call virtio_init
    jc .fail
    mov [blk_features], rax
    lea rdi, [blk_vdev]
    xor esi, esi
    lea rdx, [blk_irq]
    xor ecx, ecx
    call virtio_setup_irq
    mov edx, eax
    mov [blk_msix_entry], eax
    lea rdi, [blk_vdev]
    xor esi, esi
    mov ecx, 128
    call virtio_vq_setup
    test rax, rax
    jz .fail
    mov [blk_vq], rax
    lea rdi, [blk_vdev]
    call virtio_driver_ok
    mov rax, [blk_vdev + vdev.devcfg]
    mov rax, [rax]                  ; capacity in 512-byte sectors
    mov [blk_sectors], rax
    shr rax, 11
    mov rcx, [blk_vq]
    xor edx, edx
    cmp dword [blk_msix_entry], 0xFFFF
    sete dl
    LSTR r8, "MSI-X"
    LSTR r9, "polling"
    test edx, edx
    cmovnz r8, r9
    KLOG `virtio-blk: %u MiB, queue size %u, %s\n`, rax, [rcx + vq.size], r8
    pop rbx
    clc
    ret
.nodev:
    LSTR rdi, `virtio-blk: no device\n`
    call kputs
    pop rbx
    stc
    ret
.fail:
    LSTR rdi, `virtio-blk: init failed\n`
    call kputs
    pop rbx
    stc
    ret

; blk_irq(rdi = arg, rsi = frame)
blk_irq:
    jmp blk_process

; blk_process: reap completed requests and wake waiters
blk_process:
    push rbx
    xor ebx, ebx
.l:
    mov rdi, [blk_vq]
    call vq_get_used
    jc .done
    mov qword [rax + blkreq.done], 1
    inc ebx
    jmp .l
.done:
    test ebx, ebx
    jz .out
    lea rdi, [blk_wq]
    call waitq_wake_all
.out:
    pop rbx
    ret

; blk_submit(rdi = blkreq, rsi = data virt or 0, edx = data bytes,
;            ecx = 1 if device writes data) -> rax = 0 or -E_IO
; Blocks until the request completes.
blk_submit:
    PUSH_CALLEE
    sub rsp, 3 * sg_size + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov r14d, ecx
    ; sg[0] = header
    mov rdi, rbx
    call virt_to_phys
    mov [rsp + sg.addr], rax
    mov dword [rsp + sg.len], 16
    mov dword [rsp + sg.write], 0
    mov ebp, 1
    test r12, r12
    jz .status
    mov rdi, r12
    call virt_to_phys
    mov [rsp + sg_size + sg.addr], rax
    mov [rsp + sg_size + sg.len], r13d
    mov [rsp + sg_size + sg.write], r14d
    inc ebp
.status:
    mov rdi, rbx
    call virt_to_phys
    add rax, blkreq.status
    mov rcx, rbp
    shl rcx, 4
    mov [rsp + rcx + sg.addr], rax
    mov dword [rsp + rcx + sg.len], 1
    mov dword [rsp + rcx + sg.write], 1
    inc ebp
    mov byte [rbx + blkreq.status], 0xFF
    mov qword [rbx + blkreq.done], 0
.add:
    mov rdi, [blk_vq]
    mov rsi, rsp
    mov edx, ebp
    mov rcx, rbx
    call vq_add
    cmp rax, -1
    jne .wait
    mov edi, 1
    call thread_sleep_ms
    jmp .add
.wait:
    call blk_process
    cmp qword [rbx + blkreq.done], 0
    jne .complete
    cli
    lea rdi, [blk_wq]
    mov rsi, [ticks]
    add rsi, 2                      ; poll at least every ~20 ms
    call waitq_prepare_timeout
    cmp qword [rbx + blkreq.done], 0
    jne .cancel
    call schedule_wait
    sti
    jmp .wait
.cancel:
    lea rdi, [blk_wq]
    call waitq_cancel
    sti
.complete:
    xor eax, eax
    cmp byte [rbx + blkreq.status], 0
    je .ok
    mov rax, -E_IO
.ok:
    add rsp, 3 * sg_size + 8
    POP_CALLEE
    ret

; blk_rw(rdi = sector, rsi = count, rdx = buffer, ecx = 1 for write)
;   -> rax = 0 or -E_IO
blk_rw:
    PUSH_CALLEE
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    mov rax, r12
    add rax, r13
    cmp rax, [blk_sectors]
    ja .range
    mov edi, blkreq_size
    call kzalloc
    test rax, rax
    jz .nomem
    mov rbx, rax
    mov eax, VBLK_T_IN
    test r15d, r15d
    jz .rd
    mov eax, VBLK_T_OUT
.rd:
    mov [rbx + blkreq.type], eax
    mov [rbx + blkreq.sector], r12
    mov rdi, rbx
    mov rsi, r14
    mov rdx, r13
    shl rdx, 9
    mov ecx, r15d
    xor ecx, 1                      ; device writes when we read
    call blk_submit
    mov r12, rax
    mov rdi, rbx
    call kfree
    test r15d, r15d
    jz .stat
    inc qword [blk_writes]
    jmp .ret
.stat:
    inc qword [blk_reads]
.ret:
    mov rax, r12
    POP_CALLEE
    ret
.range:
.nomem:
    mov rax, -E_IO
    POP_CALLEE
    ret

; blk_flush -> rax = 0 or -E_IO
blk_flush:
    test qword [blk_features], VBLK_F_FLUSH
    jz .noop
    push rbx
    mov edi, blkreq_size
    call kzalloc
    mov rbx, rax
    mov dword [rbx + blkreq.type], VBLK_T_FLUSH
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call blk_submit
    push rax
    mov rdi, rbx
    call kfree
    pop rax
    pop rbx
    ret
.noop:
    xor eax, eax
    ret

section .bss
alignb 8
blk_vdev:       resb vdev_size
blk_vq:         resq 1
blk_sectors:    resq 1
blk_features:   resq 1
blk_msix_entry: resd 1
alignb 8
blk_wq:         resq 2
blk_reads:      resq 1
blk_writes:     resq 1

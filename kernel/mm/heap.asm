; =============================================================================
; heap.asm - kmalloc/kfree
;   Small blocks (<= 2048 incl. 16-byte header): power-of-two size classes
;   carved from pages. Larger: contiguous pages straight from the PMM.
;   Returned pointers are direct-map virtual addresses, 16-byte aligned.
;   Header (16 bytes before the pointer): [size of block or pages*4096][magic]
; =============================================================================
HEAP_MAGIC          equ 0x4B4F4C4250414548  ; 'HEAPBLOK'
HEAP_NCLASSES       equ 7               ; 32 .. 2048

section .text

; kmalloc(rdi = size) -> rax = pointer or 0
kmalloc:
    push rbx
    push r12
    push r13
    lea rbx, [rdi + 16]             ; total incl. header
    cmp rbx, 2048
    ja .big
    ; class: smallest 32<<c >= rbx
    xor ecx, ecx
    mov eax, 32
.cls:
    cmp rbx, rax
    jbe .have_cls
    shl eax, 1
    inc ecx
    jmp .cls
.have_cls:
    mov r12, rcx                    ; class index
    mov r13, rax                    ; block size
    lea rdi, [heap_lock]
    call spin_lock_irqsave
    mov rbx, rax                    ; flags
    mov rax, [heap_free + r12*8]
    test rax, rax
    jnz .pop
    ; refill: one page carved into blocks
    call pmm_alloc
    test rax, rax
    jz .fail_locked
    P2V rax
    mov rcx, 4096
    xor edx, edx
.carve:
    ; push block at rax+rdx
    lea rsi, [rax + rdx]
    mov rdi, [heap_free + r12*8]
    mov [rsi], rdi
    mov [heap_free + r12*8], rsi
    add rdx, r13
    cmp rdx, rcx
    jb .carve
    mov rax, [heap_free + r12*8]
.pop:
    mov rcx, [rax]
    mov [heap_free + r12*8], rcx
    mov [rax], r13
    mov rcx, HEAP_MAGIC
    mov [rax + 8], rcx
    add [heap_used], r13
    add rax, 16
    push rax
    lea rdi, [heap_lock]
    mov rsi, rbx
    call spin_unlock_irqrestore
    pop rax
    pop r13
    pop r12
    pop rbx
    ret
.fail_locked:
    lea rdi, [heap_lock]
    mov rsi, rbx
    call spin_unlock_irqrestore
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.big:
    add rbx, 0xFFF
    shr rbx, 12                     ; pages
    mov rdi, rbx
    call pmm_alloc_contig
    test rax, rax
    jz .out
    P2V rax
    shl rbx, 12
    mov [rax], rbx
    mov rcx, HEAP_MAGIC
    mov [rax + 8], rcx
    lock add [heap_used], rbx
    add rax, 16
.out:
    pop r13
    pop r12
    pop rbx
    ret

; kzalloc(rdi = size) -> zeroed allocation
kzalloc:
    push rbx
    mov rbx, rdi
    call kmalloc
    test rax, rax
    jz .out
    mov rdi, rax
    mov rcx, rbx
    mov rdx, rax
    xor eax, eax
    rep stosb
    mov rax, rdx
.out:
    pop rbx
    ret

; kfree(rdi = pointer)  (NULL is ignored)
kfree:
    test rdi, rdi
    jz .null
    push rbx
    push r12
    lea r12, [rdi - 16]
    mov rax, HEAP_MAGIC
    cmp [r12 + 8], rax
    jne .bad
    mov qword [r12 + 8], 0
    mov rax, [r12]
    cmp rax, 2048
    ja .big
    ; class index from size
    bsf rcx, rax
    sub rcx, 5
    mov rbx, rcx
    lea rdi, [heap_lock]
    call spin_lock_irqsave
    mov rsi, rax
    mov rax, [r12]
    sub [heap_used], rax
    mov rax, [heap_free + rbx*8]
    mov [r12], rax
    mov [heap_free + rbx*8], r12
    lea rdi, [heap_lock]
    call spin_unlock_irqrestore
    pop r12
    pop rbx
.null:
    ret
.big:
    lock sub [heap_used], rax
    mov rsi, rax
    shr rsi, 12
    mov rdi, r12
    V2P rdi
    call pmm_free_contig
    pop r12
    pop rbx
    ret
.bad:
    KLOG `kfree: bad pointer %p\n`, rdi
    PANIC "heap corruption"

section .data
align 8
heap_lock:      dq 0
heap_used:      dq 0

section .bss
alignb 8
heap_free:      resq HEAP_NCLASSES

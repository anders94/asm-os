; =============================================================================
; bcache.asm - block cache for the mounted filesystem (write-through, LRU)
;   All callers hold fs_mutex, so the cache itself needs no lock.
;   A pointer returned by bcache_get stays valid until BC_ENTRIES-1 other
;   blocks have been fetched.
; =============================================================================
BC_ENTRIES          equ 256

struc bce
    .block          resq 1      ; -1 = empty
    .data           resq 1
    .stamp          resq 1
endstruc

section .text

; bcache_init(rdi = block size)
bcache_init:
    push rbx
    push r12
    mov r12, rdi
    xor ebx, ebx
.l:
    imul rax, rbx, bce_size
    lea rax, [bcache + rax]
    mov qword [rax + bce.block], -1
    mov qword [rax + bce.stamp], 0
    push rax
    mov rdi, r12
    call kmalloc
    pop rcx
    test rax, rax
    jz .oom
    mov [rcx + bce.data], rax
    inc ebx
    cmp ebx, BC_ENTRIES
    jb .l
    pop r12
    pop rbx
    ret
.oom:
    PANIC "bcache: out of memory"

; bcache_slot(rdi = block) -> rax = entry (found or LRU victim), CF=0 if hit
bcache_slot:
    lea rax, [bcache]
    xor ecx, ecx
    mov r8, rax                     ; LRU candidate
    mov r9, -1                      ; LRU stamp
.l:
    cmp [rax + bce.block], rdi
    je .hit
    mov rdx, [rax + bce.stamp]
    cmp rdx, r9
    jae .n
    mov r9, rdx
    mov r8, rax
.n:
    add rax, bce_size
    inc ecx
    cmp ecx, BC_ENTRIES
    jb .l
    mov rax, r8
    stc
    ret
.hit:
    clc
    ret

; bcache_io(rdi = entry, esi = write) -> rax = 0 or -E_IO
bcache_io:
    mov rax, [rdi + bce.block]
    mov rdx, [rdi + bce.data]
    mov ecx, esi
    mov rsi, [fs_spb]               ; sectors per block
    imul rax, rsi
    add rax, [fs_part_lba]
    mov rdi, rax
    jmp blk_rw

; bcache_get(rdi = block) -> rax = data pointer, 0 on I/O error
bcache_get:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rdi
    call bcache_slot
    mov rbx, rax
    jnc .have
    mov [rbx + bce.block], r12
    mov rdi, rbx
    xor esi, esi
    call bcache_io
    test rax, rax
    jnz .err
.have:
    inc qword [bcache_clock]
    mov rax, [bcache_clock]
    mov [rbx + bce.stamp], rax
    mov rax, [rbx + bce.data]
    add rsp, 8
    pop r12
    pop rbx
    ret
.err:
    mov qword [rbx + bce.block], -1
    KLOG `bcache: I/O error reading block %u\n`, r12
    xor eax, eax
    add rsp, 8
    pop r12
    pop rbx
    ret

; bcache_get_zero(rdi = block) -> rax = data pointer of a zeroed buffer for
; the block (no disk read). Caller must bcache_write it.
bcache_get_zero:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rdi
    call bcache_slot
    mov rbx, rax
    mov [rbx + bce.block], r12
    inc qword [bcache_clock]
    mov rax, [bcache_clock]
    mov [rbx + bce.stamp], rax
    mov rdi, [rbx + bce.data]
    xor esi, esi
    mov rdx, [fs_bs]
    call memset
    mov rax, [rbx + bce.data]
    add rsp, 8
    pop r12
    pop rbx
    ret

; bcache_write(rdi = block): write the cached copy to disk -> rax 0/-E_IO
bcache_write:
    push rbx
    mov rbx, rdi
    call bcache_slot
    jc .notcached
    mov rdi, rax
    mov esi, 1
    call bcache_io
    pop rbx
    ret
.notcached:
    KLOG `bcache: write of uncached block %u\n`, rbx
    PANIC "bcache: write of uncached block"

; bcache_invalidate_all
bcache_invalidate_all:
    lea rax, [bcache]
    xor ecx, ecx
.l:
    mov qword [rax + bce.block], -1
    add rax, bce_size
    inc ecx
    cmp ecx, BC_ENTRIES
    jb .l
    ret

section .bss
alignb 8
bcache:         resb bce_size * BC_ENTRIES
bcache_clock:   resq 1

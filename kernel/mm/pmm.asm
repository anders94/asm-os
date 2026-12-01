; =============================================================================
; pmm.asm - physical page allocator (one bit per 4 KiB page, 1 = used)
; =============================================================================
section .text

; pmm_init: build the bitmap from the UEFI memory map in boot_info
pmm_init:
    PUSH_CALLEE
    mov rbx, [boot_info]
    mov rax, [rbx + bootinfo.phys_limit]
    shr rax, 12
    mov [pmm_npages], rax
    shr rax, 3                      ; bitmap bytes
    add rax, 0xFFF
    and rax, ~0xFFF
    mov [pmm_bitmap_bytes], rax

    ; find a conventional region big enough for the bitmap (above 1 MiB)
    mov r12, [rbx + bootinfo.mmap]
    P2V r12
    mov r13, [rbx + bootinfo.mmap_size]
    mov r14, [rbx + bootinfo.mmap_descsz]
    mov rsi, r12
    mov rcx, r13
.find:
    cmp rcx, r14
    jb .nospace
    cmp dword [rsi + EMD_TYPE], EFI_CONVENTIONAL
    jne .find_next
    mov rax, [rsi + EMD_PHYS]
    cmp rax, 0x100000
    jb .find_next
    mov rdx, [rsi + EMD_PAGES]
    shl rdx, 12
    cmp rdx, [pmm_bitmap_bytes]
    jb .find_next
    mov [pmm_bitmap_phys], rax
    jmp .found
.find_next:
    add rsi, r14
    sub rcx, r14
    jmp .find
.nospace:
    PANIC "pmm: no memory for bitmap"
.found:
    mov rdi, [pmm_bitmap_phys]
    P2V rdi
    mov [pmm_bitmap], rdi
    ; mark everything used
    mov rcx, [pmm_bitmap_bytes]
    shr rcx, 3
    mov rax, -1
    rep stosq

    ; free usable regions
    mov rsi, r12
    mov rcx, r13
.free_loop:
    cmp rcx, r14
    jb .free_done
    mov eax, [rsi + EMD_TYPE]
    cmp eax, EFI_CONVENTIONAL
    je .usable
    cmp eax, EFI_BOOT_CODE
    je .usable
    cmp eax, EFI_BOOT_DATA
    je .usable
    cmp eax, EFI_LOADER_CODE
    je .usable
    jmp .free_next
.usable:
    push rsi
    push rcx
    mov rdi, [rsi + EMD_PHYS]
    mov rsi, [rsi + EMD_PAGES]
    call pmm_mark_free_range
    pop rcx
    pop rsi
.free_next:
    add rsi, r14
    sub rcx, r14
    jmp .free_loop
.free_done:
    ; reserve: low 1 MiB, bitmap itself
    xor edi, edi
    mov esi, 256
    call pmm_mark_used_range
    mov rdi, [pmm_bitmap_phys]
    mov rsi, [pmm_bitmap_bytes]
    shr rsi, 12
    call pmm_mark_used_range

    ; count free pages
    xor eax, eax
    mov rsi, [pmm_bitmap]
    mov rcx, [pmm_bitmap_bytes]
    shr rcx, 3
    xor edx, edx
.count:
    mov r8, [rsi]
    not r8
    popcnt r8, r8
    add rdx, r8
    add rsi, 8
    dec rcx
    jnz .count
    mov [pmm_free_pages], rdx
    mov [pmm_total_free], rdx
    POP_CALLEE
    ret

; pmm_mark_free_range(rdi = phys, rsi = pages)  (init only, no lock)
pmm_mark_free_range:
    shr rdi, 12
    mov rdx, [pmm_bitmap]
.l:
    test rsi, rsi
    jz .done
    cmp rdi, [pmm_npages]
    jae .done
    btr [rdx], rdi
    inc rdi
    dec rsi
    jmp .l
.done:
    ret

; pmm_mark_used_range(rdi = phys, rsi = pages)  (init only, no lock)
pmm_mark_used_range:
    shr rdi, 12
    mov rdx, [pmm_bitmap]
.l:
    test rsi, rsi
    jz .done
    cmp rdi, [pmm_npages]
    jae .done
    bts [rdx], rdi
    inc rdi
    dec rsi
    jmp .l
.done:
    ret

; pmm_alloc() -> rax = physical address of a page, 0 if out of memory
pmm_alloc:
    mov edi, 1
    jmp pmm_alloc_contig

; pmm_alloc_zero() -> rax = phys addr of a zeroed page (0 on failure)
pmm_alloc_zero:
    call pmm_alloc
    test rax, rax
    jz .out
    push rax
    mov rdi, rax
    P2V rdi
    mov ecx, 512
    xor eax, eax
    rep stosq
    pop rax
.out:
    ret

; pmm_alloc_contig(rdi = pages) -> rax = phys addr of first page, 0 on failure
; Pages are not zeroed.
pmm_alloc_contig:
    PUSH_CALLEE
    mov r12, rdi                    ; wanted
    lea rdi, [pmm_lock]
    call spin_lock_irqsave
    mov r15, rax
    mov rbx, [pmm_bitmap]
    mov r13, [pmm_hint]             ; candidate start page
    xor r14d, r14d                  ; wrapped?
.search:
    mov rax, r13
    add rax, r12
    cmp rax, [pmm_npages]
    jbe .check
    ; wrap once
    test r14d, r14d
    jnz .fail
    mov r14d, 1
    xor r13d, r13d
    jmp .search
.check:
    ; fast skip: if the qword holding r13 is all ones and r13 is aligned
    test r13, 63
    jnz .bitcheck
    mov rax, r13
    shr rax, 6
    cmp qword [rbx + rax*8], -1
    jne .bitcheck
    add r13, 64
    jmp .search
.bitcheck:
    xor ecx, ecx                    ; run length
.run:
    lea rax, [r13 + rcx]
    bt [rbx], rax
    jc .busy
    inc rcx
    cmp rcx, r12
    jb .run
    ; found r12 pages at r13
    xor ecx, ecx
.mark:
    lea rax, [r13 + rcx]
    bts [rbx], rax
    inc rcx
    cmp rcx, r12
    jb .mark
    sub [pmm_free_pages], r12
    lea rax, [r13 + r12]
    mov [pmm_hint], rax
    lea rdi, [pmm_lock]
    mov rsi, r15
    call spin_unlock_irqrestore
    mov rax, r13
    shl rax, 12
    POP_CALLEE
    ret
.busy:
    lea r13, [r13 + rcx + 1]
    jmp .search
.fail:
    lea rdi, [pmm_lock]
    mov rsi, r15
    call spin_unlock_irqrestore
    xor eax, eax
    POP_CALLEE
    ret

; pmm_free(rdi = phys)
pmm_free:
    mov esi, 1
; pmm_free_contig(rdi = phys, rsi = pages)
pmm_free_contig:
    push rbx
    push r12
    push r13
    mov r12, rdi
    shr r12, 12
    mov r13, rsi
    lea rdi, [pmm_lock]
    call spin_lock_irqsave
    mov rbx, rax
    mov rdx, [pmm_bitmap]
    xor ecx, ecx
.l:
    cmp rcx, r13
    jae .done
    lea rax, [r12 + rcx]
    btr [rdx], rax
    inc rcx
    jmp .l
.done:
    add [pmm_free_pages], r13
    cmp r12, [pmm_hint]
    jae .nohint
    mov [pmm_hint], r12
.nohint:
    lea rdi, [pmm_lock]
    mov rsi, rbx
    call spin_unlock_irqrestore
    pop r13
    pop r12
    pop rbx
    ret

section .data
align 8
pmm_lock:           dq 0
pmm_hint:           dq 256

section .bss
alignb 8
pmm_bitmap:         resq 1
pmm_bitmap_phys:    resq 1
pmm_bitmap_bytes:   resq 1
pmm_npages:         resq 1
pmm_free_pages:     resq 1
pmm_total_free:     resq 1

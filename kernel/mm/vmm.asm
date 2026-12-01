; =============================================================================
; vmm.asm - page table helpers. The kernel runs on the loader's tables:
;   PML4[256] direct map of RAM (2 MiB pages), PML4[511] kernel image.
; MMIO above the direct-mapped range is added on demand, uncached.
; =============================================================================
section .text

; vmm_init: drop the low identity mapping (catches NULL derefs)
vmm_init:
    mov rax, cr3
    mov rcx, PTE_ADDR_MASK
    and rax, rcx
    mov [kernel_pml4_phys], rax
    P2V rax
    mov [kernel_pml4], rax
    mov rcx, [rax]
    mov [identity_pml4e], rcx       ; kept for the AP trampoline
    mov qword [rax], 0
    mov rax, cr3
    mov cr3, rax
    ret

; vmm_get_table(rdi = table virt, rsi = index) -> rax = next table virt
; Allocates a zeroed table if the entry is empty. Panics on OOM.
vmm_get_table:
    push rbx
    lea rbx, [rdi + rsi*8]
    mov rax, [rbx]
    test rax, PTE_P
    jnz .have
    call pmm_alloc_zero
    test rax, rax
    jz .oom
    or rax, PTE_P | PTE_W
    mov [rbx], rax
.have:
    mov rcx, PTE_ADDR_MASK
    and rax, rcx
    P2V rax
    pop rbx
    ret
.oom:
    PANIC "vmm: out of memory for page tables"

; vmm_map_mmio(rdi = phys, rsi = size) -> rax = virtual address (direct map)
; Maps in 2 MiB granules with caching disabled. Existing large pages
; covering the range get PCD|PWT set.
vmm_map_mmio:
    PUSH_CALLEE
    mov r12, rdi                    ; phys
    lea r13, [rdi + rsi]            ; end
    lea rdi, [vmm_lock]
    call spin_lock_irqsave
    mov r15, rax
    mov rbx, r12
    and rbx, ~0x1FFFFF
.loop:
    cmp rbx, r13
    jae .done
    mov rbp, DIRECT_MAP
    add rbp, rbx                    ; virtual
    ; PML4 index
    mov rsi, rbp
    shr rsi, 39
    and esi, 511
    mov rdi, [kernel_pml4]
    call vmm_get_table              ; -> PDPT
    mov rsi, rbp
    shr rsi, 30
    and esi, 511
    mov rdi, rax
    ; a 1 GiB page here? (loader never creates them, but be safe)
    call vmm_get_table              ; -> PD
    mov rsi, rbp
    shr rsi, 21
    and esi, 511
    lea rdi, [rax + rsi*8]
    mov rax, [rdi]
    test rax, PTE_P
    jz .new
    test rax, PTE_PS
    jz .next                        ; already split into 4K pages: leave it
    or rax, PTE_PCD | PTE_PWT
    mov [rdi], rax
    jmp .flush
.new:
    mov rax, rbx
    or rax, PTE_P | PTE_W | PTE_PS | PTE_PCD | PTE_PWT
    mov [rdi], rax
.flush:
    invlpg [rbp]
.next:
    add rbx, 0x200000
    jmp .loop
.done:
    lea rdi, [vmm_lock]
    mov rsi, r15
    call spin_unlock_irqrestore
    mov rax, DIRECT_MAP
    add rax, r12
    POP_CALLEE
    ret

section .data
align 8
vmm_lock:           dq 0

section .bss
alignb 8
kernel_pml4:        resq 1
kernel_pml4_phys:   resq 1
identity_pml4e:     resq 1

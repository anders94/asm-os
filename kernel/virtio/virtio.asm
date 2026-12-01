; =============================================================================
; virtio.asm - virtio 1.0 "modern" PCI transport and split virtqueues
; =============================================================================
VIRTIO_VENDOR       equ 0x1AF4

; common configuration structure
VC_DFSELECT         equ 0
VC_DF               equ 4
VC_GFSELECT         equ 8
VC_GF               equ 12
VC_MSIX_CONFIG      equ 16
VC_NUM_QUEUES       equ 18
VC_STATUS           equ 20
VC_Q_SELECT         equ 22
VC_Q_SIZE           equ 24
VC_Q_MSIX           equ 26
VC_Q_ENABLE         equ 28
VC_Q_NOTIFY_OFF     equ 30
VC_Q_DESC           equ 32
VC_Q_DRIVER         equ 40
VC_Q_DEVICE         equ 48

VS_ACK              equ 1
VS_DRIVER           equ 2
VS_DRIVER_OK        equ 4
VS_FEATURES_OK      equ 8
VS_FAILED           equ 128

VD_NEXT             equ 1
VD_WRITE            equ 2

struc vdev
    .pci            resq 1
    .common         resq 1
    .notify_base    resq 1
    .notify_mult    resq 1
    .isr            resq 1
    .devcfg         resq 1
    .msix           resq 1      ; MSI-X vectors available (0 = none)
endstruc

struc vq
    .size           resq 1
    .desc           resq 1
    .avail          resq 1
    .used           resq 1
    .notify         resq 1
    .index          resq 1
    .free_head      resq 1
    .num_free       resq 1
    .last_used      resq 1
    .avail_idx      resq 1
    .lock           resq 1
    .cookies        resq 1
    .ring_phys      resq 1
endstruc

; scatter-gather element passed to vq_add
struc sg
    .addr           resq 1      ; physical address
    .len            resd 1
    .write          resd 1      ; 1 = device writes this buffer
endstruc

section .text

; virt_to_phys(rdi = kernel virtual address) -> rax = physical
virt_to_phys:
    mov rax, KERNEL_VBASE
    cmp rdi, rax
    jb .direct
    mov rax, rdi
    mov rcx, KERNEL_VBASE
    sub rax, rcx
    mov rcx, [boot_info]
    add rax, [rcx + bootinfo.kernel_phys]
    ret
.direct:
    mov rax, rdi
    mov rcx, DIRECT_MAP
    sub rax, rcx
    ret

; virtio_init(rdi = vdev, rsi = pcidev, rdx = wanted feature bits 0..31)
;   CF=1 on failure. Leaves the device in FEATURES_OK state, MSI-X enabled.
virtio_init:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12, rsi
    mov r15, rdx
    mov [rbx + vdev.pci], r12
    mov rdi, r12
    call pci_enable

    ; walk vendor-specific capabilities
    xor r13d, r13d                  ; cap offset
.cap:
    mov rdi, r12
    mov esi, 0x09
    mov edx, r13d
    call pci_find_cap
    test rax, rax
    jz .caps_done
    mov r13, rax
    mov r14, [r12 + pcidev.cfg]
    add r14, r13                    ; r14 -> capability
    movzx esi, byte [r14 + 4]       ; BAR
    mov rdi, r12
    call pci_bar_addr
    mov ecx, [r14 + 8]
    add rax, rcx
    mov rdi, rax
    mov esi, [r14 + 12]
    call vmm_map_mmio
    movzx ecx, byte [r14 + 3]       ; cfg_type
    cmp ecx, 1
    jne .c2
    cmp qword [rbx + vdev.common], 0
    jne .cap
    mov [rbx + vdev.common], rax
    jmp .cap
.c2:
    cmp ecx, 2
    jne .c3
    cmp qword [rbx + vdev.notify_base], 0
    jne .cap
    mov [rbx + vdev.notify_base], rax
    mov ecx, [r14 + 16]
    mov [rbx + vdev.notify_mult], rcx
    jmp .cap
.c3:
    cmp ecx, 3
    jne .c4
    mov [rbx + vdev.isr], rax
    jmp .cap
.c4:
    cmp ecx, 4
    jne .cap
    cmp qword [rbx + vdev.devcfg], 0
    jne .cap
    mov [rbx + vdev.devcfg], rax
    jmp .cap
.caps_done:
    mov r14, [rbx + vdev.common]
    test r14, r14
    jz .fail
    cmp qword [rbx + vdev.notify_base], 0
    je .fail

    ; reset
    mov byte [r14 + VC_STATUS], 0
.reset_wait:
    cmp byte [r14 + VC_STATUS], 0
    je .reset_done
    pause
    jmp .reset_wait
.reset_done:
    mov byte [r14 + VC_STATUS], VS_ACK
    mov byte [r14 + VC_STATUS], VS_ACK | VS_DRIVER

    ; features: require VERSION_1 (bit 32)
    mov dword [r14 + VC_DFSELECT], 1
    mov eax, [r14 + VC_DF]
    test eax, 1
    jz .fail
    mov dword [r14 + VC_DFSELECT], 0
    mov eax, [r14 + VC_DF]
    and eax, r15d
    mov [rbx + vdev.msix], rax      ; (temporarily) remember accepted features
    mov dword [r14 + VC_GFSELECT], 0
    mov [r14 + VC_GF], eax
    mov dword [r14 + VC_GFSELECT], 1
    mov dword [r14 + VC_GF], 1
    mov byte [r14 + VC_STATUS], VS_ACK | VS_DRIVER | VS_FEATURES_OK
    test byte [r14 + VC_STATUS], VS_FEATURES_OK
    jz .fail
    mov r13, [rbx + vdev.msix]      ; accepted features -> r13
    mov word [r14 + VC_MSIX_CONFIG], 0xFFFF

    mov rdi, r12
    call pci_msix_init
    mov [rbx + vdev.msix], rax
    mov rax, r13
    POP_CALLEE
    clc
    ret
.fail:
    mov r14, [rbx + vdev.common]
    test r14, r14
    jz .fail2
    mov byte [r14 + VC_STATUS], VS_FAILED
.fail2:
    POP_CALLEE
    stc
    ret

; virtio_driver_ok(rdi = vdev)
virtio_driver_ok:
    mov rax, [rdi + vdev.common]
    or byte [rax + VC_STATUS], VS_DRIVER_OK
    ret

; virtio_vq_setup(rdi = vdev, esi = queue index, edx = MSI-X entry (0xFFFF
;   for none), ecx = maximum size) -> rax = vq or 0
virtio_vq_setup:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov r15d, ecx
    mov r14, [rbx + vdev.common]
    mov [r14 + VC_Q_SELECT], r12w
    movzx eax, word [r14 + VC_Q_SIZE]
    test eax, eax
    jz .fail
    cmp eax, r15d
    jbe .size_ok
    mov eax, r15d
.size_ok:
    cmp eax, 256
    jbe .size_ok2
    mov eax, 256
.size_ok2:
    mov r15d, eax                   ; queue size N (power of two)
    mov [r14 + VC_Q_SIZE], ax

    mov edi, vq_size
    call kzalloc
    test rax, rax
    jz .fail
    mov rbp, rax
    mov [rbp + vq.size], r15
    mov [rbp + vq.index], r12
    mov [rbp + vq.num_free], r15

    ; rings: page 0 = descriptors (16*N <= 4096), page 1 = avail @0, used @1024
    mov edi, 2
    call pmm_alloc_contig
    test rax, rax
    jz .fail
    mov [rbp + vq.ring_phys], rax
    mov rdi, rax
    P2V rdi
    push rdi
    mov ecx, 1024
    xor eax, eax
    rep stosq
    pop rdi
    mov [rbp + vq.desc], rdi
    lea rax, [rdi + 4096]
    mov [rbp + vq.avail], rax
    lea rax, [rdi + 4096 + 1024]
    mov [rbp + vq.used], rax
    ; free list
    xor ecx, ecx
.fl:
    lea eax, [ecx + 1]
    mov rdx, rcx
    shl rdx, 4
    mov [rdi + rdx + 14], ax
    inc ecx
    cmp ecx, r15d
    jb .fl
    ; cookies
    lea rdi, [r15*8]
    call kzalloc
    mov [rbp + vq.cookies], rax

    ; program the device
    mov rax, [rbp + vq.ring_phys]
    mov [r14 + VC_Q_DESC], rax
    add rax, 4096
    mov [r14 + VC_Q_DRIVER], rax
    add rax, 1024
    mov [r14 + VC_Q_DEVICE], rax
    mov [r14 + VC_Q_MSIX], r13w
    movzx eax, word [r14 + VC_Q_NOTIFY_OFF]
    imul rax, [rbx + vdev.notify_mult]
    add rax, [rbx + vdev.notify_base]
    mov [rbp + vq.notify], rax
    mov word [r14 + VC_Q_ENABLE], 1
    mov rax, rbp
    POP_CALLEE
    ret
.fail:
    xor eax, eax
    POP_CALLEE
    ret

; vq_add(rdi = vq, rsi = sg array, edx = count, rcx = cookie)
;   -> rax = head descriptor, or -1 if the ring is full. Notifies the device.
vq_add:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov r14, rcx
    lea rdi, [rbx + vq.lock]
    call spin_lock_irqsave
    mov r15, rax
    cmp [rbx + vq.num_free], r13
    jb .full
    mov rbp, [rbx + vq.free_head]   ; head
    mov rdi, [rbx + vq.desc]
    mov ecx, ebp                    ; current descriptor
    xor r8d, r8d                    ; k
.fill:
    mov rdx, rcx
    shl rdx, 4
    lea rdx, [rdi + rdx]            ; desc
    mov r9, r8
    shl r9, 4
    mov rax, [r12 + r9 + sg.addr]
    mov [rdx], rax
    mov eax, [r12 + r9 + sg.len]
    mov [rdx + 8], eax
    xor eax, eax
    cmp dword [r12 + r9 + sg.write], 0
    je .ro
    or eax, VD_WRITE
.ro:
    inc r8d
    cmp r8d, r13d
    jae .last
    or eax, VD_NEXT
    mov [rdx + 12], ax
    movzx ecx, word [rdx + 14]
    jmp .fill
.last:
    mov [rdx + 12], ax
    movzx eax, word [rdx + 14]
    mov [rbx + vq.free_head], rax
    sub [rbx + vq.num_free], r13
    mov rax, [rbx + vq.cookies]
    mov [rax + rbp*8], r14
    ; publish in the avail ring
    mov rax, [rbx + vq.avail_idx]
    mov rcx, [rbx + vq.size]
    dec rcx
    and rcx, rax
    mov rdx, [rbx + vq.avail]
    mov [rdx + 4 + rcx*2], bp
    inc rax
    mov [rbx + vq.avail_idx], rax
    sfence
    mov [rdx + 2], ax
    mfence
    mov rax, [rbx + vq.notify]
    mov rcx, [rbx + vq.index]
    mov [rax], cx
    lea rdi, [rbx + vq.lock]
    mov rsi, r15
    call spin_unlock_irqrestore
    mov rax, rbp
    POP_CALLEE
    ret
.full:
    lea rdi, [rbx + vq.lock]
    mov rsi, r15
    call spin_unlock_irqrestore
    mov rax, -1
    POP_CALLEE
    ret

; vq_get_used(rdi = vq) -> rax = cookie, rdx = length written; CF=1 if none
vq_get_used:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    lea rdi, [rbx + vq.lock]
    call spin_lock_irqsave
    mov r13, rax
    mov rdx, [rbx + vq.used]
    movzx eax, word [rdx + 2]       ; used idx
    mov rcx, [rbx + vq.last_used]
    cmp ax, cx
    je .none
    lfence
    mov rax, [rbx + vq.size]
    dec rax
    and rax, rcx
    mov r8d, [rdx + 4 + rax*8]      ; id
    mov r12d, [rdx + 4 + rax*8 + 4] ; len
    inc rcx
    mov [rbx + vq.last_used], rcx
    ; free the chain starting at r8
    mov rdi, [rbx + vq.desc]
    mov ecx, r8d
    mov r9d, 1
.chain:
    mov rdx, rcx
    shl rdx, 4
    test word [rdi + rdx + 12], VD_NEXT
    jz .chain_end
    movzx ecx, word [rdi + rdx + 14]
    inc r9d
    jmp .chain
.chain_end:
    mov rax, [rbx + vq.free_head]
    mov [rdi + rdx + 14], ax
    mov [rbx + vq.free_head], r8
    add [rbx + vq.num_free], r9
    mov rax, [rbx + vq.cookies]
    mov rax, [rax + r8*8]
    push rax
    lea rdi, [rbx + vq.lock]
    mov rsi, r13
    call spin_unlock_irqrestore
    pop rax
    mov edx, r12d
    pop r13
    pop r12
    pop rbx
    clc
    ret
.none:
    lea rdi, [rbx + vq.lock]
    mov rsi, r13
    call spin_unlock_irqrestore
    pop r13
    pop r12
    pop rbx
    stc
    ret

; virtio_setup_irq(rdi = vdev, esi = MSI-X entry, rdx = handler, rcx = arg)
;   -> eax = MSI-X entry to give the queue (0xFFFF if MSI-X unavailable)
virtio_setup_irq:
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12d, esi
    mov r13, rdx
    mov r14, rcx
    cmp [rbx + vdev.msix], r12
    jbe .none
    call irq_alloc_vector
    test eax, eax
    jz .none
    push rax
    mov edi, eax
    mov rsi, r13
    mov rdx, r14
    call irq_register
    pop rdx
    mov rdi, [rbx + vdev.pci]
    mov esi, r12d
    mov ecx, [bsp_apic_id]
    call pci_msix_set
    mov eax, r12d
    jmp .out
.none:
    mov eax, 0xFFFF
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

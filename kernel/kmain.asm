; =============================================================================
; kmain.asm - late initialisation in thread context (may block)
; =============================================================================
section .text
kmain_init:
    push rbx
    call rtc_read_unix
    mov [boot_unix_time], rax
    mov rax, [gs:percpu.current]
    mov qword [rax + thread.cwd], EXT2_ROOT_INO
    call pci_init
    call blk_init
    jc .nodisk
    call ext2_mount
.nodisk:
    call net_init
    pop rbx
    ret

; =============================================================================
; serial.asm - 16550 UART on COM1 (polled TX, interrupt-driven RX)
; =============================================================================
COM1                equ 0x3F8
COM_DATA            equ COM1 + 0
COM_IER             equ COM1 + 1
COM_FCR             equ COM1 + 2
COM_LCR             equ COM1 + 3
COM_MCR             equ COM1 + 4
COM_LSR             equ COM1 + 5

SERIAL_RXBUF        equ 1024        ; power of two

section .text

; serial_init: 115200 8N1, FIFOs on, RX interrupt disabled (enabled later)
serial_init:
    mov dx, COM_IER
    xor eax, eax
    out dx, al
    mov dx, COM_LCR
    mov al, 0x80                    ; DLAB
    out dx, al
    mov dx, COM_DATA
    mov al, 1                       ; divisor 1 = 115200
    out dx, al
    mov dx, COM_IER
    xor eax, eax
    out dx, al
    mov dx, COM_LCR
    mov al, 0x03                    ; 8N1
    out dx, al
    mov dx, COM_FCR
    mov al, 0xC7
    out dx, al
    mov dx, COM_MCR
    mov al, 0x0B                    ; DTR | RTS | OUT2 (IRQ enable)
    out dx, al
    ret

; serial_putc: dil = char. Clobbers rax only.
serial_putc:
    push rdx
    mov dx, COM_LSR
.wait:
    in al, dx
    test al, 0x20
    jz .wait_pause
    mov dx, COM_DATA
    mov eax, edi
    out dx, al
    pop rdx
    ret
.wait_pause:
    pause
    jmp .wait

; serial_enable_rx_irq: enable "data available" interrupt
serial_enable_rx_irq:
    mov dx, COM_IER
    mov al, 1
    out dx, al
    ret

; serial_irq: drain the UART into the RX ring buffer, wake readers.
serial_irq:
    push rbx
.loop:
    mov dx, COM_LSR
    in al, dx
    test al, 1
    jz .done
    mov dx, COM_DATA
    in al, dx
    mov ecx, [serial_rx_head]
    mov edx, ecx
    sub edx, [serial_rx_tail]
    cmp edx, SERIAL_RXBUF
    jae .loop                       ; full: drop
    mov ebx, ecx
    and ebx, SERIAL_RXBUF - 1
    mov [serial_rxbuf + rbx], al
    inc ecx
    mov [serial_rx_head], ecx
    jmp .loop
.done:
    lea rdi, [serial_waitq]
    call waitq_wake_all
    pop rbx
    ret

; serial_getc: block until a byte is available. Returns al (zero-extended).
serial_getc:
.again:
    pushfq
    cli
    mov ecx, [serial_rx_tail]
    cmp ecx, [serial_rx_head]
    jne .have
    ; nothing: sleep on the wait queue (waitq_wait re-enables interrupts)
    lea rdi, [serial_waitq]
    call waitq_prepare
    ; re-check after queuing to avoid lost wakeups
    mov ecx, [serial_rx_tail]
    cmp ecx, [serial_rx_head]
    jne .have_cancel
    call schedule_wait
    popfq
    jmp .again
.have_cancel:
    lea rdi, [serial_waitq]
    call waitq_cancel
.have:
    mov eax, ecx
    and eax, SERIAL_RXBUF - 1
    movzx eax, byte [serial_rxbuf + rax]
    inc ecx
    mov [serial_rx_tail], ecx
    popfq
    ret

; serial_poll_getc: non-blocking; returns eax = char or -1
serial_poll_getc:
    pushfq
    cli
    mov ecx, [serial_rx_tail]
    cmp ecx, [serial_rx_head]
    je .none
    mov eax, ecx
    and eax, SERIAL_RXBUF - 1
    movzx eax, byte [serial_rxbuf + rax]
    inc ecx
    mov [serial_rx_tail], ecx
    popfq
    ret
.none:
    mov eax, -1
    popfq
    ret

section .bss
alignb 8
serial_rx_head:     resd 1
serial_rx_tail:     resd 1
serial_waitq:       resq 4
serial_rxbuf:       resb SERIAL_RXBUF

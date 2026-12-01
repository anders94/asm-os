; =============================================================================
; print.asm - formatted output
;
; Format specifiers:  %[-][0][width]<conv>
;   %d signed decimal   %u unsigned decimal   %x hex   %p 16-digit hex
;   %s string           %c char               %%     literal percent
;   %I IPv4 address (u32 in network byte order, as stored in memory)
;   %M MAC address (pointer to 6 bytes)
; =============================================================================
section .text

; fmt_core
;   rdi = format string
;   rsi = pointer to array of 64-bit args
;   rdx = output callback: called with dil=char, rsi=ctx; may clobber rax,rdi,rsi
;   rcx = ctx
; returns rax = number of characters produced
fmt_core:
    PUSH_CALLEE
    sub rsp, 72                     ; [rsp..rsp+63] digit scratch
    mov r12, rdi                    ; fmt
    mov r13, rsi                    ; args
    mov r14, rdx                    ; callback
    mov r15, rcx                    ; ctx
    xor ebx, ebx                    ; count

%macro EMIT 1
    mov edi, %1
    mov rsi, r15
    call r14
    inc rbx
%endmacro

.next:
    movzx eax, byte [r12]
    inc r12
    test al, al
    jz .done
    cmp al, '%'
    je .spec
    EMIT eax
    jmp .next

.spec:
    xor r8d, r8d                    ; r8 = left-justify
    xor r9d, r9d                    ; r9 = zero-pad
    xor r10d, r10d                  ; r10 = width
.flags:
    movzx eax, byte [r12]
    cmp al, '-'
    jne .not_minus
    mov r8d, 1
    inc r12
    jmp .flags
.not_minus:
    cmp al, '0'
    jne .width
    mov r9d, 1
    inc r12
    jmp .flags
.width:
    movzx eax, byte [r12]
    sub eax, '0'
    cmp eax, 9
    ja .conv
    imul r10d, r10d, 10
    add r10d, eax
    inc r12
    jmp .width
.conv:
    movzx eax, byte [r12]
    inc r12
    cmp al, 'l'                     ; ignore length modifiers
    je .conv
    cmp al, 'd'
    je .c_d
    cmp al, 'u'
    je .c_u
    cmp al, 'o'
    je .c_o
    cmp al, 'x'
    je .c_x
    cmp al, 'p'
    je .c_p
    cmp al, 's'
    je .c_s
    cmp al, 'c'
    je .c_c
    cmp al, 'I'
    je .c_ip
    cmp al, 'M'
    je .c_mac
    cmp al, 0
    je .done_back
    EMIT eax                        ; '%%' or unknown: print literally
    jmp .next
.done_back:
    dec r12
    jmp .next

.c_c:
    mov rax, [r13]
    add r13, 8
    EMIT eax
    jmp .next

.c_p:
    mov r10d, 16
    mov r9d, 1
.c_x:
    mov ecx, 16
    xor r11d, r11d                  ; not signed
    jmp .number
.c_o:
    mov ecx, 8
    xor r11d, r11d
    jmp .number
.c_u:
    mov ecx, 10
    xor r11d, r11d
    jmp .number
.c_d:
    mov ecx, 10
    mov r11d, 1

; number: value from args, base ecx, signed if r11
.number:
    mov rax, [r13]
    add r13, 8
    xor ebp, ebp                    ; ebp = negative flag
    test r11d, r11d
    jz .num_conv
    test rax, rax
    jns .num_conv
    neg rax
    mov ebp, 1
.num_conv:
    lea rdi, [rsp + 64]             ; write digits backwards
    xor esi, esi                    ; digit count
.num_loop:
    xor edx, edx
    div rcx
    cmp dl, 10
    jb .num_dec
    add dl, 'a' - 10 - '0'
.num_dec:
    add dl, '0'
    dec rdi
    mov [rdi], dl
    inc esi
    test rax, rax
    jnz .num_loop
    ; rdi -> digits, esi = count. total length = esi + ebp
    mov r11, rdi
    mov edx, esi
    add edx, ebp
    sub r10d, edx                   ; r10 = padding needed (may be negative)
    ; right-justified, space padding
    test r8d, r8d
    jnz .num_sign
    test r9d, r9d
    jnz .num_sign
.num_lpad:
    test r10d, r10d
    jle .num_sign
    push r11
    push rsi
    EMIT ' '
    pop rsi
    pop r11
    dec r10d
    jmp .num_lpad
.num_sign:
    test ebp, ebp
    jz .num_zpad
    push r11
    push rsi
    EMIT '-'
    pop rsi
    pop r11
.num_zpad:
    test r9d, r9d
    jz .num_digits
    test r8d, r8d
    jnz .num_digits
.num_zloop:
    test r10d, r10d
    jle .num_digits
    push r11
    push rsi
    EMIT '0'
    pop rsi
    pop r11
    dec r10d
    jmp .num_zloop
.num_digits:
    mov ebp, esi                    ; reuse ebp as counter
.num_dloop:
    movzx eax, byte [r11]
    inc r11
    push r11
    EMIT eax
    pop r11
    dec ebp
    jnz .num_dloop
    ; left-justified trailing spaces
    test r8d, r8d
    jz .next
.num_rpad:
    test r10d, r10d
    jle .next
    EMIT ' '
    dec r10d
    jmp .num_rpad

.c_s:
    mov rbp, [r13]
    add r13, 8
    test rbp, rbp
    jnz .s_ok
    lea rbp, [rel s_null]
.s_ok:
    ; length
    xor ecx, ecx
.s_len:
    cmp byte [rbp + rcx], 0
    je .s_have_len
    inc ecx
    jmp .s_len
.s_have_len:
    sub r10d, ecx
    test r8d, r8d
    jnz .s_body
.s_lpad:
    test r10d, r10d
    jle .s_body
    EMIT ' '
    dec r10d
    jmp .s_lpad
.s_body:
    movzx eax, byte [rbp]
    test al, al
    jz .s_rpad
    inc rbp
    EMIT eax
    jmp .s_body
.s_rpad:
    test r8d, r8d
    jz .next
.s_rloop:
    test r10d, r10d
    jle .next
    EMIT ' '
    dec r10d
    jmp .s_rloop

.c_ip:
    mov rbp, [r13]                  ; u32, first octet in low byte
    add r13, 8
    mov r10d, 4
.ip_loop:
    movzx eax, bpl
    call .emit_dec_small
    shr ebp, 8
    dec r10d
    jz .next
    EMIT '.'
    jmp .ip_loop

.c_mac:
    mov rbp, [r13]
    add r13, 8
    mov r10d, 6
.mac_loop:
    movzx eax, byte [rbp]
    inc rbp
    call .emit_hex2
    dec r10d
    jz .next
    EMIT ':'
    jmp .mac_loop

; emit eax (0..255) in decimal
.emit_dec_small:
    push rax
    cmp eax, 100
    jb .eds_2
    xor edx, edx
    mov ecx, 100
    div ecx
    push rdx
    add eax, '0'
    EMIT eax
    pop rax
    xor edx, edx
    mov ecx, 10
    div ecx
    push rdx
    add eax, '0'
    EMIT eax
    pop rax
    jmp .eds_1
.eds_2:
    cmp eax, 10
    jb .eds_1
    xor edx, edx
    mov ecx, 10
    div ecx
    push rdx
    add eax, '0'
    EMIT eax
    pop rax
.eds_1:
    add eax, '0'
    EMIT eax
    pop rax
    ret

; emit al as two hex digits
.emit_hex2:
    push rax
    shr eax, 4
    and eax, 0xF
    movzx eax, byte [hexdigits + rax]
    EMIT eax
    pop rax
    and eax, 0xF
    movzx eax, byte [hexdigits + rax]
    EMIT eax
    ret

.done:
    mov rax, rbx
    add rsp, 72
    POP_CALLEE
    ret

; -----------------------------------------------------------------------------
; Build a 16-entry arg array on the stack from register args starting at the
; given position, followed by stack args. Used by kprintf/ksprintf.

; kprintf(fmt, ...): print to the console (serial). Returns chars printed.
kprintf:
    push rbp
    mov rbp, rsp
    sub rsp, 128
    mov [rsp + 0], rsi
    mov [rsp + 8], rdx
    mov [rsp + 16], rcx
    mov [rsp + 24], r8
    mov [rsp + 32], r9
    ; stack args 6.. at [rbp+16]
    mov rax, [rbp + 16]
    mov [rsp + 40], rax
    mov rax, [rbp + 24]
    mov [rsp + 48], rax
    mov rax, [rbp + 32]
    mov [rsp + 56], rax
    mov rax, [rbp + 40]
    mov [rsp + 64], rax
    mov rax, [rbp + 48]
    mov [rsp + 72], rax
    push rbx
    push r12
    mov r12, rdi
    lea rdi, [rel console_lock]
    call spin_lock_irqsave
    mov rbx, rax
    mov rdi, r12
    lea rsi, [rsp + 16]
    lea rdx, [rel console_putc_cb]
    xor ecx, ecx
    call fmt_core
    mov r12, rax
    lea rdi, [rel console_lock]
    mov rsi, rbx
    call spin_unlock_irqrestore
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

; ksprintf(buf, fmt, ...): format into buf, NUL-terminate. Returns length.
ksprintf:
    push rbp
    mov rbp, rsp
    sub rsp, 128
    mov [rsp + 0], rdx
    mov [rsp + 8], rcx
    mov [rsp + 16], r8
    mov [rsp + 24], r9
    mov rax, [rbp + 16]
    mov [rsp + 32], rax
    mov rax, [rbp + 24]
    mov [rsp + 40], rax
    mov rax, [rbp + 32]
    mov [rsp + 48], rax
    mov rax, [rbp + 40]
    mov [rsp + 56], rax
    mov [rsp + 120], rdi            ; ctx: running buffer pointer
    mov rdi, rsi
    mov rsi, rsp
    lea rdx, [rel sprintf_cb]
    lea rcx, [rsp + 120]
    call fmt_core
    mov rcx, [rsp + 120]
    mov byte [rcx], 0
    leave
    ret

sprintf_cb:
    mov rax, [rsi]
    mov [rax], dil
    inc qword [rsi]
    ret

console_putc_cb:
    cmp dil, 10
    jne .plain
    push rdi
    mov edi, 13
    call serial_putc
    pop rdi
.plain:
    jmp serial_putc

; kputs(str): print string (no newline added)
kputs:
    mov rsi, rdi
    LSTR rdi, "%s"
    jmp kprintf

; kputc(dil): print one char (takes the console lock)
kputc:
    push rbx
    push r12
    mov r12d, edi
    lea rdi, [rel console_lock]
    call spin_lock_irqsave
    mov rbx, rax
    mov edi, r12d
    call console_putc_cb
    lea rdi, [rel console_lock]
    mov rsi, rbx
    call spin_unlock_irqrestore
    pop r12
    pop rbx
    ret

; panic(msg): print and stop all CPUs. Never returns.
panic:
    cli
    mov r12, rdi
    ; force-release console lock so we can always print
    mov qword [rel console_lock], 0
    call smp_halt_others
    LSTR rdi, `\n*** KERNEL PANIC on cpu %u: %s\n`
    xor esi, esi
    cmp byte [rel percpu_ready], 0
    je .nocpu
    mov rsi, [gs:percpu.id]
.nocpu:
    mov rdx, r12
    call kprintf
.halt:
    cli
    hlt
    jmp .halt

section .rodata
hexdigits:  db "0123456789abcdef"
s_null:     db "(null)", 0

section .data
align 8
console_lock:   dq 0

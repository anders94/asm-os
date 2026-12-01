; =============================================================================
; util.asm - memory and string helpers (C-like semantics)
; =============================================================================
section .text

; memcpy(rdi = dst, rsi = src, rdx = n) -> rax = dst
memcpy:
    mov rax, rdi
    mov rcx, rdx
    rep movsb
    ret

; memmove(rdi = dst, rsi = src, rdx = n) -> rax = dst
memmove:
    mov rax, rdi
    mov rcx, rdx
    cmp rdi, rsi
    jbe .fwd
    lea rsi, [rsi + rcx - 1]
    lea rdi, [rdi + rcx - 1]
    std
    rep movsb
    cld
    ret
.fwd:
    rep movsb
    ret

; memset(rdi = dst, esi = byte, rdx = n) -> rax = dst
memset:
    mov r8, rdi
    mov eax, esi
    mov rcx, rdx
    rep stosb
    mov rax, r8
    ret

; memcmp(rdi, rsi, rdx = n) -> eax = 0 if equal, else difference
memcmp:
    xor eax, eax
    test rdx, rdx
    jz .out
.l:
    movzx eax, byte [rdi]
    movzx ecx, byte [rsi]
    sub eax, ecx
    jnz .out
    inc rdi
    inc rsi
    dec rdx
    jnz .l
.out:
    ret

; strlen(rdi) -> rax
strlen:
    xor eax, eax
.l:
    cmp byte [rdi + rax], 0
    je .out
    inc rax
    jmp .l
.out:
    ret

; strcmp(rdi, rsi) -> eax (0 if equal)
strcmp:
.l:
    movzx eax, byte [rdi]
    movzx ecx, byte [rsi]
    sub eax, ecx
    jnz .out
    test ecx, ecx
    jz .out
    inc rdi
    inc rsi
    jmp .l
.out:
    ret

; strncpy0(rdi = dst, rsi = src, rdx = size): copy, always NUL-terminate
strncpy0:
    test rdx, rdx
    jz .out
    dec rdx
.l:
    test rdx, rdx
    jz .term
    mov al, [rsi]
    test al, al
    jz .term
    mov [rdi], al
    inc rdi
    inc rsi
    dec rdx
    jmp .l
.term:
    mov byte [rdi], 0
.out:
    ret

; parse_uint(rdi = string) -> rax = value, rdx = pointer past digits,
;   CF=1 if no digits. Accepts decimal or 0x-prefixed hex.
parse_uint:
    xor eax, eax
    mov rdx, rdi
    cmp byte [rdx], '0'
    jne .dec
    cmp byte [rdx + 1], 'x'
    jne .dec
    add rdx, 2
    mov r8, rdx
.hex:
    movzx ecx, byte [rdx]
    cmp ecx, '0'
    jb .hexend
    cmp ecx, '9'
    jbe .hd
    or ecx, 0x20
    cmp ecx, 'a'
    jb .hexend
    cmp ecx, 'f'
    ja .hexend
    sub ecx, 'a' - 10
    jmp .hadd
.hd:
    sub ecx, '0'
.hadd:
    shl rax, 4
    add rax, rcx
    inc rdx
    jmp .hex
.hexend:
    cmp rdx, r8
    je .none
    clc
    ret
.dec:
    mov r8, rdx
.dl:
    movzx ecx, byte [rdx]
    sub ecx, '0'
    cmp ecx, 9
    ja .decend
    imul rax, rax, 10
    add rax, rcx
    inc rdx
    jmp .dl
.decend:
    cmp rdx, r8
    je .none
    clc
    ret
.none:
    stc
    ret

; parse_ip(rdi = "a.b.c.d") -> eax = address in network order (first octet
;   in low byte), rdx = end pointer, CF=1 on syntax error
parse_ip:
    push rbx
    push r12
    xor ebx, ebx                    ; result
    xor r12d, r12d                  ; octet index
.oct:
    call parse_uint
    jc .bad
    cmp rax, 255
    ja .bad
    mov ecx, r12d
    shl ecx, 3
    shl eax, cl
    or ebx, eax
    inc r12d
    cmp r12d, 4
    je .done
    cmp byte [rdx], '.'
    jne .bad
    lea rdi, [rdx + 1]
    jmp .oct
.done:
    mov eax, ebx
    pop r12
    pop rbx
    clc
    ret
.bad:
    pop r12
    pop rbx
    stc
    ret

; =============================================================================
; rtc.asm - read the CMOS real-time clock once at boot (UTC assumed)
; =============================================================================
section .text

; cmos_read(edi = register) -> eax
cmos_read:
    mov eax, edi
    out 0x70, al
    in al, 0x71
    movzx eax, al
    ret

; bcd_fix(eax) -> eax: convert from BCD unless the RTC is in binary mode
bcd_fix:
    test byte [rtc_binary], 1
    jnz .out
    mov ecx, eax
    shr ecx, 4
    and eax, 0xF
    imul ecx, ecx, 10
    add eax, ecx
.out:
    ret

; rtc_read_unix -> rax = seconds since 1970-01-01
rtc_read_unix:
    PUSH_CALLEE
.wait:
    mov edi, 0x0A
    call cmos_read
    test al, 0x80                   ; update in progress
    jnz .wait
    mov edi, 0x0B
    call cmos_read
    shr eax, 2
    and eax, 1
    mov [rtc_binary], al
    mov edi, 0
    call cmos_read
    call bcd_fix
    mov r12, rax                    ; sec
    mov edi, 2
    call cmos_read
    call bcd_fix
    mov r13, rax                    ; min
    mov edi, 4
    call cmos_read
    mov ebx, eax
    and eax, 0x7F
    call bcd_fix
    mov r14, rax                    ; hour (24h assumed; fix 12h PM)
    test ebx, 0x80
    jz .h24
    add r14, 12
    cmp r14, 24
    jb .h24
    sub r14, 12
.h24:
    mov edi, 7
    call cmos_read
    call bcd_fix
    mov r15, rax                    ; day
    mov edi, 8
    call cmos_read
    call bcd_fix
    mov rbp, rax                    ; month
    mov edi, 9
    call cmos_read
    call bcd_fix
    add eax, 2000
    mov ebx, eax                    ; year
    ; days since epoch
    xor ecx, ecx                    ; days
    mov edx, 1970
.years:
    cmp edx, ebx
    jae .months
    add ecx, 365
    mov edi, edx
    call is_leap
    add ecx, eax
    inc edx
    jmp .years
.months:
    lea rax, [rbp - 1]
    cmp rax, 11
    ja .days
    movzx eax, word [month_days + rax*2]
    add ecx, eax
    cmp rbp, 2
    jbe .days
    mov edi, ebx
    call is_leap
    add ecx, eax
.days:
    lea eax, [r15 - 1]
    add ecx, eax
    mov rax, rcx
    imul rax, rax, 86400
    imul rcx, r14, 3600
    add rax, rcx
    imul rcx, r13, 60
    add rax, rcx
    add rax, r12
    POP_CALLEE
    ret

; is_leap(edi = year) -> eax = 1 if leap. Preserves rcx, rdx.
is_leap:
    push rcx
    push rdx
    mov eax, edi
    xor edx, edx
    mov ecx, 400
    div ecx
    test edx, edx
    jz .yes
    mov eax, edi
    xor edx, edx
    mov ecx, 100
    div ecx
    test edx, edx
    jz .no
    test edi, 3
    jz .yes
.no:
    xor eax, eax
    pop rdx
    pop rcx
    ret
.yes:
    mov eax, 1
    pop rdx
    pop rcx
    ret

section .rodata
align 2
month_days: dw 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334

section .bss
rtc_binary: resb 1

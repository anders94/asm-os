; =============================================================================
; tcp.asm - minimal TCP
;
;   - passive (listen/accept) and active (connect) open, 3-way handshake
;   - in-order receive only (out-of-order segments are dropped and re-ACKed)
;   - go-back-N retransmission with exponential backoff (RTO 500 ms .. 8 s)
;   - FIN handling in all closing states, TIME_WAIT of 2 s, RST handling
;   - MSS option on SYN, receive window = free space in a 16 KiB ring
;
; All functions run with net_mutex held unless noted. Sequence numbers are
; 32-bit and compared with signed differences.
; =============================================================================
TCP_MAX             equ 64
TCP_RXBUF           equ 16384           ; power of two
TCP_TXBUF           equ 16384
TCP_RTO_INIT        equ 50              ; ticks (500 ms)
TCP_RTO_MAX         equ 800
TCP_MAX_RETRIES     equ 8
TCP_TW_TICKS        equ 200
TCP_BACKLOG         equ 16
TCP_MSS             equ 1460

TF_FIN              equ 0x01
TF_SYN              equ 0x02
TF_RST              equ 0x04
TF_PSH              equ 0x08
TF_ACK              equ 0x10

TCP_CLOSED          equ 0
TCP_LISTEN          equ 1
TCP_SYN_SENT        equ 2
TCP_SYN_RCVD        equ 3
TCP_ESTABLISHED     equ 4
TCP_FIN_WAIT_1      equ 5
TCP_FIN_WAIT_2      equ 6
TCP_CLOSE_WAIT      equ 7
TCP_CLOSING         equ 8
TCP_LAST_ACK        equ 9
TCP_TIME_WAIT       equ 10

struc tcb
    .in_use         resq 1
    .state          resq 1
    .lport          resq 1
    .rport          resq 1
    .rip            resq 1
    .iss            resq 1
    .snd_una        resq 1
    .snd_nxt        resq 1
    .snd_wnd        resq 1
    .rcv_nxt        resq 1
    .mss            resq 1
    .rx_buf         resq 1
    .rx_head        resq 1
    .rx_tail        resq 1
    .tx_buf         resq 1
    .tx_len         resq 1
    .fin_pending    resq 1
    .fin_sent       resq 1
    .fin_rcvd       resq 1
    .rto            resq 1
    .rexmit_at      resq 1
    .retries        resq 1
    .tw_until       resq 1
    .error          resq 1
    .app_ref        resq 1
    .parent         resq 1
    .acceptq        resq 1
    .accept_next    resq 1
    .backlog        resq 1
    .wq             resq 2
    .rx_bytes       resq 1
    .tx_bytes       resq 1
endstruc

section .text

; tcp_alloc -> rax = zeroed TCB with buffers, or 0
tcp_alloc:
    push rbx
    push r12
    sub rsp, 8
    lea rbx, [tcp_table]
    xor r12d, r12d
.find:
    cmp qword [rbx + tcb.in_use], 0
    je .got
    add rbx, tcb_size
    inc r12d
    cmp r12d, TCP_MAX
    jb .find
    xor eax, eax
    jmp .out
.got:
    mov rdi, rbx
    xor esi, esi
    mov edx, tcb_size
    call memset
    mov edi, TCP_RXBUF
    call kmalloc
    test rax, rax
    jz .fail
    mov [rbx + tcb.rx_buf], rax
    mov edi, TCP_TXBUF
    call kmalloc
    test rax, rax
    jz .fail_rx
    mov [rbx + tcb.tx_buf], rax
    mov qword [rbx + tcb.in_use], 1
    mov qword [rbx + tcb.rto], TCP_RTO_INIT
    mov qword [rbx + tcb.mss], 536
    mov rax, rbx
    jmp .out
.fail_rx:
    mov rdi, [rbx + tcb.rx_buf]
    call kfree
.fail:
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; tcp_free(rdi = tcb)
tcp_free:
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + tcb.rx_buf]
    call kfree
    mov rdi, [rbx + tcb.tx_buf]
    call kfree
    mov qword [rbx + tcb.in_use], 0
    mov qword [rbx + tcb.state], TCP_CLOSED
    pop rbx
    ret

; tcp_maybe_free(rdi = tcb): free if closed and nobody owns it
tcp_maybe_free:
    cmp qword [rdi + tcb.state], TCP_CLOSED
    jne .out
    cmp qword [rdi + tcb.app_ref], 0
    jne .out
    jmp tcp_free
.out:
    ret

; tcp_set_closed(rdi = tcb, rsi = error): enter CLOSED, wake, maybe free
tcp_set_closed:
    push rbx
    mov rbx, rdi
    cmp qword [rbx + tcb.error], 0
    jne .haserr
    mov [rbx + tcb.error], rsi
.haserr:
    mov qword [rbx + tcb.state], TCP_CLOSED
    mov qword [rbx + tcb.rexmit_at], 0
    lea rdi, [rbx + tcb.wq]
    call waitq_wake_all
    mov rdi, rbx
    call tcp_maybe_free
    pop rbx
    ret

; tcp_rx_free(rdi = tcb) -> rax = free bytes in the receive ring
tcp_rx_free:
    mov rax, [rdi + tcb.rx_head]
    sub rax, [rdi + tcb.rx_tail]
    neg rax
    add rax, TCP_RXBUF
    ret

; tcp_send_seg(rdi = tcb, esi = flags, edx = seq, rcx = data, r8 = len)
;   Builds and transmits one segment. -> rax = 0 / -errno
tcp_send_seg:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov r14, rcx
    mov r15, r8
    call pkt_alloc
    test rax, rax
    jz .nomem
    mov rbp, rax
    ; header length: 24 with MSS option on SYN
    mov ecx, 20
    test r12d, TF_SYN
    jz .hl
    mov ecx, 24
.hl:
    push rcx
    lea rdi, [rbp + PKT_L4]
    mov eax, [rbx + tcb.lport]
    xchg al, ah
    mov [rdi], ax
    mov eax, [rbx + tcb.rport]
    xchg al, ah
    mov [rdi + 2], ax
    mov eax, r13d
    bswap eax
    mov [rdi + 4], eax
    xor eax, eax
    test r12d, TF_ACK
    jz .noack
    mov eax, [rbx + tcb.rcv_nxt]
    bswap eax
.noack:
    mov [rdi + 8], eax
    mov eax, ecx
    shl eax, 2                      ; (hl/4) << 4
    mov [rdi + 12], al
    mov [rdi + 13], r12b
    push rdi
    mov rdi, rbx
    call tcp_rx_free
    pop rdi
    cmp rax, 0xFFFF
    jbe .w
    mov eax, 0xFFFF
.w:
    xchg al, ah
    mov [rdi + 14], ax
    mov dword [rdi + 16], 0         ; checksum, urgent
    pop rcx
    cmp ecx, 24
    jne .noopt
    mov dword [rdi + 20], 0xB4050402 ; MSS 1460
.noopt:
    ; payload
    push rcx
    test r15, r15
    jz .nodata
    lea rdi, [rbp + PKT_L4 + rcx]
    mov rsi, r14
    mov rdx, r15
    call memcpy
.nodata:
    pop rcx
    add rcx, r15                    ; segment length
    mov r14, rcx
    mov edi, [net_ip]
    mov esi, [rbx + tcb.rip]
    mov edx, IPPROTO_TCP
    call pseudo_sum
    mov edx, eax
    lea rdi, [rbp + PKT_L4]
    mov rsi, r14
    call csum_add
    call csum_fold
    mov [rbp + PKT_L4 + 16], ax
    mov rdi, rbp
    mov esi, [rbx + tcb.rip]
    mov edx, IPPROTO_TCP
    mov rcx, r14
    call ip_output
    POP_CALLEE
    ret
.nomem:
    mov rax, -E_NOMEM
    POP_CALLEE
    ret

; tcp_send_ack(rdi = tcb)
tcp_send_ack:
    mov edx, [rdi + tcb.snd_nxt]
    mov esi, TF_ACK
    xor ecx, ecx
    xor r8d, r8d
    jmp tcp_send_seg

; tcp_arm(rdi = tcb): start the retransmit timer if not running
tcp_arm:
    cmp qword [rdi + tcb.rexmit_at], 0
    jne .out
    mov rax, [ticks]
    add rax, [rdi + tcb.rto]
    mov [rdi + tcb.rexmit_at], rax
.out:
    ret

; tcp_output(rdi = tcb): send pending data within the window, then FIN
tcp_output:
    PUSH_CALLEE
    mov rbx, rdi
    mov rax, [rbx + tcb.state]
    cmp rax, TCP_ESTABLISHED
    je .ok
    cmp rax, TCP_CLOSE_WAIT
    je .ok
    cmp rax, TCP_FIN_WAIT_1
    je .ok
    cmp rax, TCP_CLOSING
    je .ok
    cmp rax, TCP_LAST_ACK
    jne .out
.ok:
.data:
    cmp qword [rbx + tcb.fin_sent], 0
    jne .out
    mov r12d, [rbx + tcb.snd_nxt]
    sub r12d, [rbx + tcb.snd_una]   ; in flight
    mov r13, [rbx + tcb.tx_len]
    sub r13, r12                    ; unsent
    jbe .fin
    mov rax, [rbx + tcb.snd_wnd]
    sub rax, r12
    jbe .blocked                    ; window full
    cmp r13, rax
    jbe .n1
    mov r13, rax
.n1:
    cmp r13, [rbx + tcb.mss]
    jbe .n2
    mov r13, [rbx + tcb.mss]
.n2:
    mov rdi, rbx
    mov esi, TF_ACK | TF_PSH
    mov edx, [rbx + tcb.snd_nxt]
    mov rcx, [rbx + tcb.tx_buf]
    add rcx, r12
    mov r8, r13
    call tcp_send_seg
    test rax, rax
    jnz .arm                        ; e.g. ARP miss: let the timer retry
    add [rbx + tcb.snd_nxt], r13d
    mov rdi, rbx
    call tcp_arm
    jmp .data
.blocked:
    mov rdi, rbx
    call tcp_arm                    ; zero-window probe via retransmit
    jmp .out
.fin:
    cmp qword [rbx + tcb.fin_pending], 0
    je .out
    mov rdi, rbx
    mov esi, TF_FIN | TF_ACK
    mov edx, [rbx + tcb.snd_nxt]
    xor ecx, ecx
    xor r8d, r8d
    call tcp_send_seg
    inc dword [rbx + tcb.snd_nxt]
    mov qword [rbx + tcb.fin_sent], 1
    cmp qword [rbx + tcb.state], TCP_ESTABLISHED
    jne .notest
    mov qword [rbx + tcb.state], TCP_FIN_WAIT_1
.notest:
    cmp qword [rbx + tcb.state], TCP_CLOSE_WAIT
    jne .arm
    mov qword [rbx + tcb.state], TCP_LAST_ACK
.arm:
    mov rdi, rbx
    call tcp_arm
.out:
    POP_CALLEE
    ret

; tcp_retransmit(rdi = tcb): retransmission timer expired
tcp_retransmit:
    push rbx
    mov rbx, rdi
    mov qword [rbx + tcb.rexmit_at], 0
    inc qword [rbx + tcb.retries]
    cmp qword [rbx + tcb.retries], TCP_MAX_RETRIES
    ja .giveup
    inc qword [tcp_retransmits]
    mov rax, [rbx + tcb.rto]
    shl rax, 1
    cmp rax, TCP_RTO_MAX
    jbe .rto
    mov eax, TCP_RTO_MAX
.rto:
    mov [rbx + tcb.rto], rax
    mov rax, [rbx + tcb.state]
    cmp rax, TCP_SYN_SENT
    je .syn
    cmp rax, TCP_SYN_RCVD
    je .synack
    ; go back N
    mov eax, [rbx + tcb.snd_una]
    mov [rbx + tcb.snd_nxt], rax
    mov qword [rbx + tcb.fin_sent], 0
    cmp qword [rbx + tcb.snd_wnd], 0
    jne .go
    mov qword [rbx + tcb.snd_wnd], 1  ; probe a zero window
.go:
    mov rdi, rbx
    call tcp_output
    jmp .out
.syn:
    mov rdi, rbx
    mov esi, TF_SYN
    mov edx, [rbx + tcb.iss]
    xor ecx, ecx
    xor r8d, r8d
    call tcp_send_seg
    mov rdi, rbx
    call tcp_arm
    jmp .out
.synack:
    mov rdi, rbx
    mov esi, TF_SYN | TF_ACK
    mov edx, [rbx + tcb.iss]
    xor ecx, ecx
    xor r8d, r8d
    call tcp_send_seg
    mov rdi, rbx
    call tcp_arm
    jmp .out
.giveup:
    mov rdi, rbx
    mov rsi, -E_TIMEDOUT
    call tcp_set_closed
.out:
    pop rbx
    ret

; tcp_timer: called by the network thread once per tick
tcp_timer:
    push rbx
    push r12
    sub rsp, 8
    lea rbx, [tcp_table]
    xor r12d, r12d
.l:
    cmp qword [rbx + tcb.in_use], 0
    je .n
    cmp qword [rbx + tcb.state], TCP_TIME_WAIT
    jne .rex
    mov rax, [ticks]
    cmp rax, [rbx + tcb.tw_until]
    jb .n
    mov rdi, rbx
    xor esi, esi
    call tcp_set_closed
    jmp .n
.rex:
    mov rax, [rbx + tcb.rexmit_at]
    test rax, rax
    jz .n
    cmp [ticks], rax
    jb .n
    mov rdi, rbx
    call tcp_retransmit
.n:
    add rbx, tcb_size
    inc r12d
    cmp r12d, TCP_MAX
    jb .l
    add rsp, 8
    pop r12
    pop rbx
    ret

; tcp_find(edi = local port, esi = remote ip, edx = remote port)
;   -> rax = connected TCB, or 0
tcp_find:
    lea rax, [tcp_table]
    xor ecx, ecx
.l:
    cmp qword [rax + tcb.in_use], 0
    je .n
    mov r8, [rax + tcb.state]
    cmp r8, TCP_LISTEN
    je .n
    cmp r8, TCP_CLOSED
    je .n
    cmp [rax + tcb.lport], rdi
    jne .n
    cmp [rax + tcb.rip], esi
    jne .n
    cmp [rax + tcb.rport], rdx
    je .out
.n:
    add rax, tcb_size
    inc ecx
    cmp ecx, TCP_MAX
    jb .l
    xor eax, eax
.out:
    ret

; tcp_find_listener(edi = port) -> rax = TCB or 0
tcp_find_listener:
    lea rax, [tcp_table]
    xor ecx, ecx
.l:
    cmp qword [rax + tcb.in_use], 0
    je .n
    cmp qword [rax + tcb.state], TCP_LISTEN
    jne .n
    cmp [rax + tcb.lport], rdi
    je .out
.n:
    add rax, tcb_size
    inc ecx
    cmp ecx, TCP_MAX
    jb .l
    xor eax, eax
.out:
    ret

; tcp_reset_reply(rdi = IP header, rsi = TCP header, rdx = segment length)
;   Answer a segment that has no connection with a RST.
tcp_reset_reply:
    push rbx
    push r12
    push r13
    sub rsp, tcb_size
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    ; fake TCB on the stack
    mov eax, [rbx + 12]
    mov [rsp + tcb.rip], rax
    movzx eax, word [r12 + 2]
    xchg al, ah
    mov [rsp + tcb.lport], rax
    movzx eax, word [r12]
    xchg al, ah
    mov [rsp + tcb.rport], rax
    mov qword [rsp + tcb.rx_head], 0
    mov qword [rsp + tcb.rx_tail], 0
    test byte [r12 + 13], TF_ACK
    jz .noack
    mov edx, [r12 + 8]
    bswap edx
    mov rdi, rsp
    mov esi, TF_RST
    jmp .send
.noack:
    ; ack = seq + seglen (+1 for SYN, +1 for FIN)
    mov eax, [r12 + 4]
    bswap eax
    add eax, r13d
    test byte [r12 + 13], TF_SYN
    jz .nosyn
    inc eax
.nosyn:
    test byte [r12 + 13], TF_FIN
    jz .nofin
    inc eax
.nofin:
    mov [rsp + tcb.rcv_nxt], rax
    mov rdi, rsp
    mov esi, TF_RST | TF_ACK
    xor edx, edx
.send:
    xor ecx, ecx
    xor r8d, r8d
    call tcp_send_seg
    add rsp, tcb_size
    pop r13
    pop r12
    pop rbx
    ret

; tcp_parse_mss(rdi = TCP header, rsi = header length) -> rax = MSS or 536
tcp_parse_mss:
    lea rcx, [rdi + 20]
    lea rdx, [rdi + rsi]
.l:
    cmp rcx, rdx
    jae .def
    movzx eax, byte [rcx]
    test eax, eax
    jz .def
    cmp eax, 1
    jne .kind
    inc rcx
    jmp .l
.kind:
    cmp eax, 2
    jne .skip
    movzx eax, word [rcx + 2]
    xchg al, ah
    cmp eax, TCP_MSS
    jbe .out
    mov eax, TCP_MSS
.out:
    ret
.skip:
    movzx eax, byte [rcx + 1]
    cmp eax, 2
    jb .def
    add rcx, rax
    jmp .l
.def:
    mov eax, 536
    ret

; tcp_rx_copy(rdi = tcb, rsi = data, rdx = len): append to the receive ring
tcp_rx_copy:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.l:
    test r13, r13
    jz .out
    mov rax, [rbx + tcb.rx_head]
    and eax, TCP_RXBUF - 1
    mov rcx, TCP_RXBUF
    sub rcx, rax                    ; contiguous space to end of ring
    cmp rcx, r13
    jbe .c
    mov rcx, r13
.c:
    push rcx
    mov rdi, [rbx + tcb.rx_buf]
    add rdi, rax
    mov rsi, r12
    mov rdx, rcx
    call memcpy
    pop rcx
    add [rbx + tcb.rx_head], rcx
    add [rbx + tcb.rx_bytes], rcx
    add r12, rcx
    sub r13, rcx
    jmp .l
.out:
    pop r13
    pop r12
    pop rbx
    ret

; tcp_input(rdi = IP header, rsi = ihl, rdx = total length)
tcp_input:
    PUSH_CALLEE
    sub rsp, 56
    ; [rsp+0] ip hdr, [rsp+8] seg len, [rsp+16] data len, [rsp+24] seq,
    ; [rsp+32] ack, [rsp+40] flags, [rsp+48] window
    mov [rsp], rdi
    lea r12, [rdi + rsi]            ; TCP header
    mov r13, rdx
    sub r13, rsi                    ; segment length
    mov [rsp + 8], r13
    cmp r13, 20
    jb .drop
    mov edi, [rdi + 12]
    mov rax, [rsp]
    mov esi, [rax + 16]
    mov edx, IPPROTO_TCP
    mov ecx, r13d
    call pseudo_sum
    mov edx, eax
    mov rdi, r12
    mov rsi, r13
    call csum_add
    call csum_fold
    test eax, eax
    jnz .drop
    movzx r14d, byte [r12 + 12]
    shr r14d, 4
    shl r14d, 2                     ; header length
    cmp r14, 20
    jb .drop
    cmp r14, r13
    ja .drop
    mov rax, r13
    sub rax, r14
    mov [rsp + 16], rax             ; data length
    mov eax, [r12 + 4]
    bswap eax
    mov [rsp + 24], rax
    mov eax, [r12 + 8]
    bswap eax
    mov [rsp + 32], rax
    movzx eax, byte [r12 + 13]
    mov [rsp + 40], rax
    movzx eax, word [r12 + 14]
    xchg al, ah
    mov [rsp + 48], rax
    inc qword [tcp_rx_segs]

    ; demultiplex
    movzx edi, word [r12 + 2]
    rol di, 8
    mov rax, [rsp]
    mov esi, [rax + 12]
    movzx edx, word [r12]
    rol dx, 8
    call tcp_find
    test rax, rax
    jnz .have
    movzx edi, word [r12 + 2]
    rol di, 8
    call tcp_find_listener
    test rax, rax
    jz .noconn
    mov rbx, rax
    mov rax, [rsp + 40]
    and eax, TF_SYN | TF_ACK | TF_RST
    cmp eax, TF_SYN
    jne .noconn_rst
    call .handle_syn
    jmp .drop
.noconn_rst:
    test qword [rsp + 40], TF_RST
    jnz .drop
.noconn:
    test qword [rsp + 40], TF_RST
    jnz .drop
    mov rdi, [rsp]
    mov rsi, r12
    mov rdx, [rsp + 16]
    call tcp_reset_reply
    jmp .drop

.have:
    mov rbx, rax
    mov r15, [rsp + 40]             ; flags
    cmp qword [rbx + tcb.state], TCP_SYN_SENT
    je .syn_sent

    ; ---- synchronized states ----
    test r15d, TF_RST
    jz .no_rst
    mov eax, [rsp + 24]
    sub eax, [rbx + tcb.rcv_nxt]
    cmp eax, TCP_RXBUF              ; seq within the window?
    jae .drop
    mov rdi, rbx
    mov rsi, -E_CONNRESET
    call tcp_set_closed
    jmp .drop
.no_rst:
    test r15d, TF_SYN
    jz .no_syn
    cmp qword [rbx + tcb.state], TCP_SYN_RCVD
    jne .ack_only                   ; unexpected SYN: just re-ACK
    mov rdi, rbx                    ; retransmitted SYN: resend SYN-ACK
    mov esi, TF_SYN | TF_ACK
    mov edx, [rbx + tcb.iss]
    xor ecx, ecx
    xor r8d, r8d
    call tcp_send_seg
    jmp .drop
.no_syn:
    test r15d, TF_ACK
    jz .drop

    ; ---- ACK processing ----
    cmp qword [rbx + tcb.state], TCP_SYN_RCVD
    jne .ack_normal
    mov eax, [rsp + 32]
    cmp eax, [rbx + tcb.snd_nxt]
    jne .bad_ack_rst
    mov [rbx + tcb.snd_una], rax
    mov rax, [rsp + 48]
    mov [rbx + tcb.snd_wnd], rax
    mov qword [rbx + tcb.state], TCP_ESTABLISHED
    mov qword [rbx + tcb.rexmit_at], 0
    mov qword [rbx + tcb.retries], 0
    mov qword [rbx + tcb.rto], TCP_RTO_INIT
    ; hand to the listener's accept queue
    mov rdi, [rbx + tcb.parent]
    test rdi, rdi
    jz .data
    cmp qword [rdi + tcb.state], TCP_LISTEN
    jne .data
    mov qword [rbx + tcb.app_ref], 1
    mov rax, [rdi + tcb.acceptq]
    mov [rbx + tcb.accept_next], rax
    mov [rdi + tcb.acceptq], rbx
    inc qword [rdi + tcb.backlog]
    add rdi, tcb.wq
    call waitq_wake_all
    jmp .data
.bad_ack_rst:
    mov rdi, [rsp]
    mov rsi, r12
    mov rdx, [rsp + 16]
    call tcp_reset_reply
    jmp .drop

.ack_normal:
    mov eax, [rsp + 32]             ; ack
    mov ecx, eax
    sub ecx, [rbx + tcb.snd_una]    ; newly acked
    jle .ack_old
    mov edx, [rbx + tcb.snd_nxt]
    sub edx, eax
    js .ack_future                  ; acks something we never sent
    ; advance
    mov [rbx + tcb.snd_una], rax
    mov rax, [rsp + 48]
    mov [rbx + tcb.snd_wnd], rax
    mov r13d, ecx
    cmp r13, [rbx + tcb.tx_len]
    jbe .dacked
    mov r13, [rbx + tcb.tx_len]
.dacked:
    test r13, r13
    jz .nodata_acked
    mov rdi, [rbx + tcb.tx_buf]
    lea rsi, [rdi + r13]
    mov rdx, [rbx + tcb.tx_len]
    sub rdx, r13
    sub [rbx + tcb.tx_len], r13
    add [rbx + tcb.tx_bytes], r13
    call memmove
.nodata_acked:
    mov qword [rbx + tcb.retries], 0
    mov qword [rbx + tcb.rto], TCP_RTO_INIT
    mov qword [rbx + tcb.rexmit_at], 0
    mov eax, [rbx + tcb.snd_una]
    cmp eax, [rbx + tcb.snd_nxt]
    je .all_acked
    mov rdi, rbx
    call tcp_arm
    jmp .acked_done
.all_acked:
    cmp qword [rbx + tcb.fin_sent], 0
    je .acked_done
    ; our FIN is acknowledged
    mov rax, [rbx + tcb.state]
    cmp rax, TCP_FIN_WAIT_1
    jne .fa2
    mov qword [rbx + tcb.state], TCP_FIN_WAIT_2
    jmp .acked_done
.fa2:
    cmp rax, TCP_CLOSING
    jne .fa3
    mov qword [rbx + tcb.state], TCP_TIME_WAIT
    mov rax, [ticks]
    add rax, TCP_TW_TICKS
    mov [rbx + tcb.tw_until], rax
    jmp .acked_done
.fa3:
    cmp rax, TCP_LAST_ACK
    jne .acked_done
    mov rdi, rbx
    xor esi, esi
    call tcp_set_closed
    jmp .drop
.acked_done:
    lea rdi, [rbx + tcb.wq]
    call waitq_wake_all
    jmp .data
.ack_old:
    ; duplicate / old ACK: still take a window update if it is current
    jnz .data
    mov rax, [rsp + 48]
    mov [rbx + tcb.snd_wnd], rax
    jmp .data
.ack_future:
    mov rdi, rbx
    call tcp_send_ack
    jmp .drop

    ; ---- data ----
.data:
    mov r13, [rsp + 16]             ; data length
    test r13, r13
    jz .fin
    mov rax, [rbx + tcb.state]
    cmp rax, TCP_ESTABLISHED
    je .accept_data
    cmp rax, TCP_FIN_WAIT_1
    je .accept_data
    cmp rax, TCP_FIN_WAIT_2
    jne .ack_only
.accept_data:
    mov eax, [rsp + 24]
    cmp eax, [rbx + tcb.rcv_nxt]
    jne .ack_only                   ; out of order: drop, re-ACK
    mov rdi, rbx
    call tcp_rx_free
    cmp r13, rax
    jbe .fits
    mov r13, rax
.fits:
    test r13, r13
    jz .ack_only
    mov rdi, rbx
    lea rsi, [r12 + r14]
    mov rdx, r13
    call tcp_rx_copy
    add [rbx + tcb.rcv_nxt], r13d
    lea rdi, [rbx + tcb.wq]
    call waitq_wake_all
    ; a FIN is only in order if we took all the data
    cmp r13, [rsp + 16]
    jne .ack_only
    test r15d, TF_FIN
    jnz .fin_inorder
    mov rdi, rbx
    call tcp_send_ack
    jmp .output

.fin:
    test r15d, TF_FIN
    jz .output
    mov eax, [rsp + 24]
    cmp eax, [rbx + tcb.rcv_nxt]
    jne .ack_only                   ; retransmitted or out-of-order FIN
.fin_inorder:
    mov rax, [rbx + tcb.state]
    cmp rax, TCP_ESTABLISHED
    je .fin_est
    cmp rax, TCP_FIN_WAIT_1
    je .fin_fw1
    cmp rax, TCP_FIN_WAIT_2
    je .fin_fw2
    jmp .ack_only
.fin_est:
    mov qword [rbx + tcb.state], TCP_CLOSE_WAIT
    jmp .fin_common
.fin_fw1:
    mov qword [rbx + tcb.state], TCP_CLOSING
    jmp .fin_common
.fin_fw2:
    mov qword [rbx + tcb.state], TCP_TIME_WAIT
    mov rax, [ticks]
    add rax, TCP_TW_TICKS
    mov [rbx + tcb.tw_until], rax
.fin_common:
    inc dword [rbx + tcb.rcv_nxt]
    mov qword [rbx + tcb.fin_rcvd], 1
    mov rdi, rbx
    call tcp_send_ack
    lea rdi, [rbx + tcb.wq]
    call waitq_wake_all
    jmp .output

.ack_only:
    mov rdi, rbx
    call tcp_send_ack
.output:
    mov rdi, rbx
    call tcp_output
    jmp .drop

    ; ---- SYN_SENT ----
.syn_sent:
    test r15d, TF_ACK
    jz .ss_noack
    mov eax, [rsp + 32]
    cmp eax, [rbx + tcb.snd_nxt]
    je .ss_noack
    test r15d, TF_RST
    jnz .drop
    mov rdi, [rsp]
    mov rsi, r12
    mov rdx, [rsp + 16]
    call tcp_reset_reply
    jmp .drop
.ss_noack:
    test r15d, TF_RST
    jz .ss_norst
    test r15d, TF_ACK
    jz .drop
    mov rdi, rbx
    mov rsi, -E_CONNREFUSED
    call tcp_set_closed
    jmp .drop
.ss_norst:
    test r15d, TF_SYN
    jz .drop
    test r15d, TF_ACK
    jz .drop                        ; simultaneous open not supported
    mov rax, [rsp + 24]
    inc eax
    mov [rbx + tcb.rcv_nxt], rax
    mov rax, [rsp + 32]
    mov [rbx + tcb.snd_una], rax
    mov rax, [rsp + 48]
    mov [rbx + tcb.snd_wnd], rax
    mov rdi, r12
    mov rsi, r14
    call tcp_parse_mss
    mov [rbx + tcb.mss], rax
    mov qword [rbx + tcb.state], TCP_ESTABLISHED
    mov qword [rbx + tcb.rexmit_at], 0
    mov qword [rbx + tcb.retries], 0
    mov qword [rbx + tcb.rto], TCP_RTO_INIT
    mov rdi, rbx
    call tcp_send_ack
    lea rdi, [rbx + tcb.wq]
    call waitq_wake_all
    jmp .drop

.drop:
    add rsp, 56
    POP_CALLEE
    ret

; .handle_syn: rbx = listener, r12 = TCP header, r14 = header length,
; stack frame of tcp_input is 8 bytes up (return address)
.handle_syn:
    push rbp
    mov rbp, rbx
    cmp qword [rbp + tcb.backlog], TCP_BACKLOG
    jae .hs_out
    call tcp_alloc
    test rax, rax
    jz .hs_out
    mov rbx, rax
    mov qword [rbx + tcb.state], TCP_SYN_RCVD
    mov rax, [rbp + tcb.lport]
    mov [rbx + tcb.lport], rax
    mov rax, [rsp + 16]             ; ip header (frame: rbp, ret, then locals)
    mov eax, [rax + 12]
    mov [rbx + tcb.rip], rax
    movzx eax, word [r12]
    rol ax, 8
    mov [rbx + tcb.rport], rax
    mov rax, [rsp + 16 + 24]        ; seq
    inc eax
    mov [rbx + tcb.rcv_nxt], rax
    mov rax, [rsp + 16 + 48]        ; window
    mov [rbx + tcb.snd_wnd], rax
    call net_rand
    mov [rbx + tcb.iss], rax
    mov [rbx + tcb.snd_una], rax
    inc eax
    mov [rbx + tcb.snd_nxt], rax
    mov rdi, r12
    mov rsi, r14
    call tcp_parse_mss
    mov [rbx + tcb.mss], rax
    mov [rbx + tcb.parent], rbp
    mov rdi, rbx
    mov esi, TF_SYN | TF_ACK
    mov edx, [rbx + tcb.iss]
    xor ecx, ecx
    xor r8d, r8d
    call tcp_send_seg
    mov rdi, rbx
    call tcp_arm
.hs_out:
    mov rbx, rbp
    pop rbp
    ret

; -----------------------------------------------------------------------------
; socket API (called WITHOUT net_mutex; may block)
; -----------------------------------------------------------------------------

%macro NET_LOCK 0
    lea rdi, [net_mutex]
    call mutex_lock
%endmacro
%macro NET_UNLOCK 0
    push rax
    lea rdi, [net_mutex]
    call mutex_unlock
    pop rax
%endmacro

; tcp_wait(rdi = tcb): with net_mutex held, sleep on the TCB's wait queue
; (up to 1 s) and re-acquire the mutex.
tcp_wait:
    push rbx
    mov rbx, rdi
    cli
    lea rdi, [rbx + tcb.wq]
    mov rsi, [ticks]
    add rsi, 100
    call waitq_prepare_timeout
    lea rdi, [net_mutex]
    call mutex_unlock
    call schedule_wait
    sti
    lea rdi, [net_mutex]
    call mutex_lock
    pop rbx
    ret

; tcp_listen(edi = port) -> rax = listening TCB or -errno
tcp_listen:
    push rbx
    push r12
    sub rsp, 8
    mov r12d, edi
    NET_LOCK
    mov edi, r12d
    call tcp_find_listener
    test rax, rax
    jnz .busy
    call tcp_alloc
    test rax, rax
    jz .nomem
    mov qword [rax + tcb.state], TCP_LISTEN
    mov [rax + tcb.lport], r12
    mov qword [rax + tcb.app_ref], 1
    jmp .out
.busy:
    mov rax, -E_EXIST
    jmp .out
.nomem:
    mov rax, -E_NOMEM
.out:
    NET_UNLOCK
    add rsp, 8
    pop r12
    pop rbx
    ret

; tcp_accept(rdi = listener) -> rax = connected TCB (blocks)
tcp_accept:
    push rbx
    mov rbx, rdi
    NET_LOCK
.again:
    mov rax, [rbx + tcb.acceptq]
    test rax, rax
    jnz .pop
    cmp qword [rbx + tcb.state], TCP_LISTEN
    jne .closed
    mov rdi, rbx
    call tcp_wait
    jmp .again
.pop:
    mov rcx, [rax + tcb.accept_next]
    mov [rbx + tcb.acceptq], rcx
    dec qword [rbx + tcb.backlog]
    mov qword [rax + tcb.parent], 0
    NET_UNLOCK
    pop rbx
    ret
.closed:
    mov rax, -E_INVAL
    NET_UNLOCK
    pop rbx
    ret

; tcp_connect(edi = ip, esi = port) -> rax = TCB or -errno (blocks)
tcp_connect:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    call arp_resolve_wait
    test eax, eax
    jz .unreach
    NET_LOCK
    call tcp_alloc
    test rax, rax
    jz .nomem
    mov rbx, rax
    mov [rbx + tcb.rip], r12
    mov [rbx + tcb.rport], r13
    call net_rand
    and eax, 0x3FFF
    add eax, 49152
    mov [rbx + tcb.lport], rax
    call net_rand
    mov [rbx + tcb.iss], rax
    mov [rbx + tcb.snd_una], rax
    inc eax
    mov [rbx + tcb.snd_nxt], rax
    mov qword [rbx + tcb.state], TCP_SYN_SENT
    mov qword [rbx + tcb.app_ref], 1
    mov rdi, rbx
    mov esi, TF_SYN
    mov edx, [rbx + tcb.iss]
    xor ecx, ecx
    xor r8d, r8d
    call tcp_send_seg
    mov rdi, rbx
    call tcp_arm
.wait:
    cmp qword [rbx + tcb.state], TCP_SYN_SENT
    jne .done
    mov rdi, rbx
    call tcp_wait
    jmp .wait
.done:
    cmp qword [rbx + tcb.state], TCP_ESTABLISHED
    je .ok
    mov r12, [rbx + tcb.error]
    test r12, r12
    jnz .err
    mov r12, -E_CONNREFUSED
.err:
    mov qword [rbx + tcb.app_ref], 0
    mov rdi, rbx
    call tcp_maybe_free
    mov rax, r12
    NET_UNLOCK
    jmp .out
.ok:
    mov rax, rbx
    NET_UNLOCK
    jmp .out
.nomem:
    mov rax, -E_NOMEM
    NET_UNLOCK
    jmp .out
.unreach:
    mov rax, -E_HOSTUNREACH
.out:
    pop r13
    pop r12
    pop rbx
    ret

; tcp_send(rdi = tcb, rsi = data, rdx = len) -> rax = len or -errno (blocks)
tcp_send:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r15, rdx
    NET_LOCK
.loop:
    test r13, r13
    jz .done
    mov rax, [rbx + tcb.error]
    test rax, rax
    jnz .out
    mov rax, [rbx + tcb.state]
    cmp rax, TCP_ESTABLISHED
    je .can
    cmp rax, TCP_CLOSE_WAIT
    je .can
    mov rax, -E_CONNRESET
    jmp .out
.can:
    mov r14, TCP_TXBUF
    sub r14, [rbx + tcb.tx_len]
    jnz .space
    mov rdi, rbx
    call tcp_wait
    jmp .loop
.space:
    cmp r14, r13
    jbe .n
    mov r14, r13
.n:
    mov rdi, [rbx + tcb.tx_buf]
    add rdi, [rbx + tcb.tx_len]
    mov rsi, r12
    mov rdx, r14
    call memcpy
    add [rbx + tcb.tx_len], r14
    add r12, r14
    sub r13, r14
    mov rdi, rbx
    call tcp_output
    jmp .loop
.done:
    mov rax, r15
.out:
    NET_UNLOCK
    POP_CALLEE
    ret

; tcp_recv(rdi = tcb, rsi = buf, rdx = len) -> rax = bytes, 0 at EOF, -errno
tcp_recv:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    NET_LOCK
.loop:
    mov r14, [rbx + tcb.rx_head]
    sub r14, [rbx + tcb.rx_tail]    ; available
    jnz .have
    cmp qword [rbx + tcb.fin_rcvd], 0
    jne .eof
    mov rax, [rbx + tcb.error]
    test rax, rax
    jnz .out
    cmp qword [rbx + tcb.state], TCP_CLOSED
    je .eof
    mov rdi, rbx
    call tcp_wait
    jmp .loop
.have:
    mov rdi, rbx
    call tcp_rx_free
    mov rbp, rax                    ; free space before reading
    cmp r14, r13
    jbe .n
    mov r14, r13
.n:
    xor r15d, r15d                  ; copied
.copy:
    cmp r15, r14
    jae .copied
    mov rax, [rbx + tcb.rx_tail]
    and eax, TCP_RXBUF - 1
    mov rcx, TCP_RXBUF
    sub rcx, rax
    mov rdx, r14
    sub rdx, r15
    cmp rcx, rdx
    jbe .c
    mov rcx, rdx
.c:
    push rcx
    lea rdi, [r12 + r15]
    mov rsi, [rbx + tcb.rx_buf]
    add rsi, rax
    mov rdx, rcx
    call memcpy
    pop rcx
    add [rbx + tcb.rx_tail], rcx
    add r15, rcx
    jmp .copy
.copied:
    ; window update if the window had (nearly) closed
    cmp rbp, TCP_MSS * 2
    jae .nowu
    mov rdi, rbx
    call tcp_send_ack
.nowu:
    mov rax, r15
    jmp .out
.eof:
    xor eax, eax
.out:
    NET_UNLOCK
    POP_CALLEE
    ret

; tcp_close(rdi = tcb): release the application's handle
tcp_close:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    NET_LOCK
    mov qword [rbx + tcb.app_ref], 0
    mov rax, [rbx + tcb.state]
    cmp rax, TCP_LISTEN
    je .listener
    cmp rax, TCP_SYN_SENT
    je .abort
    cmp rax, TCP_CLOSED
    je .free
    mov qword [rbx + tcb.fin_pending], 1
    mov rdi, rbx
    call tcp_output
    jmp .out
.listener:
    ; reset connections still waiting to be accepted
    lea r12, [tcp_table]
    xor ecx, ecx
.lc:
    cmp qword [r12 + tcb.in_use], 0
    je .ln
    cmp [r12 + tcb.parent], rbx
    jne .ln
    push rcx
    mov rdi, r12
    mov esi, TF_RST | TF_ACK
    mov edx, [r12 + tcb.snd_nxt]
    xor ecx, ecx
    xor r8d, r8d
    call tcp_send_seg
    mov rdi, r12
    call tcp_free
    pop rcx
.ln:
    add r12, tcb_size
    inc ecx
    cmp ecx, TCP_MAX
    jb .lc
.abort:
    mov qword [rbx + tcb.state], TCP_CLOSED
.free:
    mov rdi, rbx
    call tcp_maybe_free
.out:
    NET_UNLOCK
    add rsp, 8
    pop r12
    pop rbx
    ret

section .rodata
align 8
tcp_state_names:
    dq ts0, ts1, ts2, ts3, ts4, ts5, ts6, ts7, ts8, ts9, ts10
ts0:  db "CLOSED", 0
ts1:  db "LISTEN", 0
ts2:  db "SYN_SENT", 0
ts3:  db "SYN_RCVD", 0
ts4:  db "ESTABLISHED", 0
ts5:  db "FIN_WAIT_1", 0
ts6:  db "FIN_WAIT_2", 0
ts7:  db "CLOSE_WAIT", 0
ts8:  db "CLOSING", 0
ts9:  db "LAST_ACK", 0
ts10: db "TIME_WAIT", 0

section .bss
alignb 8
tcp_table:          resb tcb_size * TCP_MAX
tcp_rx_segs:        resq 1
tcp_retransmits:    resq 1

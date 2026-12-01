; =============================================================================
; ip.asm - Ethernet demux, ARP, IPv4, ICMP, UDP
;   IPv4 addresses are u32 in network order as stored in memory.
;   Port numbers are kept in host order and swapped when (de)serialised.
; =============================================================================
ARP_ENTRIES         equ 32
IPPROTO_ICMP        equ 1
IPPROTO_TCP         equ 6
IPPROTO_UDP         equ 17
E_HOSTUNREACH       equ 113
IP_BROADCAST        equ 0xFFFFFFFF

struc arpent
    .ip             resd 1
    .mac            resb 6
    .pad            resb 6
endstruc

section .text

; eth_input(rdi = frame, rsi = length)   [net_mutex held]
eth_input:
    cmp rsi, 14
    jb .out
    mov ax, [rdi + 12]
    lea rdx, [rdi + 6]              ; source MAC
    add rdi, 14
    sub rsi, 14
    cmp ax, ETH_P_ARP
    je arp_input
    cmp ax, ETH_P_IP
    je ip_input
.out:
    ret

; -----------------------------------------------------------------------------
; ARP
; -----------------------------------------------------------------------------

; arp_find(edi = ip) -> rax = entry or 0
arp_find:
    lea rax, [arp_table]
    xor ecx, ecx
.l:
    cmp [rax + arpent.ip], edi
    je .out
    add rax, arpent_size
    inc ecx
    cmp ecx, ARP_ENTRIES
    jb .l
    xor eax, eax
.out:
    ret

; arp_update(edi = ip, rsi = MAC)
arp_update:
    test edi, edi
    jz .out
    cmp edi, IP_BROADCAST
    je .out
    push rsi
    call arp_find
    pop rsi
    test rax, rax
    jnz .set
    mov ecx, [arp_next]
    inc dword [arp_next]
    and ecx, ARP_ENTRIES - 1
    imul ecx, ecx, arpent_size
    lea rax, [arp_table + rcx]
    mov [rax + arpent.ip], edi
.set:
    mov ecx, [rsi]
    mov [rax + arpent.mac], ecx
    mov cx, [rsi + 4]
    mov [rax + arpent.mac + 4], cx
.out:
    ret

; arp_get(edi = ip) -> rax = MAC pointer or 0
arp_get:
    call arp_find
    test rax, rax
    jz .out
    add rax, arpent.mac
.out:
    ret

; arp_send(esi = oper (1/2, host order), rdi = target MAC (0 = broadcast),
;          edx = target IP)
arp_send:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12d, esi
    mov r13, rdi
    mov r14d, edx
    call pkt_alloc
    test rax, rax
    jz .out
    mov rbx, rax
    lea rdi, [rbx + PKT_IP]         ; ARP payload follows the Ethernet header
    mov dword [rdi], 0x00080100     ; htype 1, ptype 0x0800
    mov word [rdi + 4], 0x0406      ; hlen 6, plen 4
    mov eax, r12d
    xchg al, ah
    mov [rdi + 6], ax
    mov eax, [net_mac]
    mov [rdi + 8], eax
    mov ax, [net_mac + 4]
    mov [rdi + 12], ax
    mov eax, [net_ip]
    mov [rdi + 14], eax
    test r13, r13
    jz .tha_zero
    mov eax, [r13]
    mov [rdi + 18], eax
    mov ax, [r13 + 4]
    mov [rdi + 22], ax
.tha_zero:
    mov [rdi + 24], r14d
    lea rsi, [eth_broadcast]
    test r13, r13
    jz .bcast
    mov rsi, r13
.bcast:
    mov rdi, rbx
    mov dx, ETH_P_ARP
    mov ecx, 28
    call eth_output
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; arp_request(edi = ip)
arp_request:
    mov edx, edi
    xor edi, edi
    mov esi, 1
    jmp arp_send

; arp_input(rdi = arp, rsi = length, rdx = source MAC)
arp_input:
    cmp rsi, 28
    jb .out
    cmp dword [rdi], 0x00080100
    jne .out
    push rbx
    mov rbx, rdi
    mov edi, [rbx + 14]             ; sender IP
    lea rsi, [rbx + 8]              ; sender MAC
    call arp_update
    cmp word [rbx + 6], 0x0100      ; request?
    jne .done
    mov eax, [net_ip]
    test eax, eax
    jz .done
    cmp [rbx + 24], eax
    jne .done
    mov esi, 2
    lea rdi, [rbx + 8]
    mov edx, [rbx + 14]
    call arp_send
.done:
    pop rbx
.out:
    ret

; next_hop(edi = destination) -> eax = IP to resolve
next_hop:
    mov eax, edi
    cmp edi, IP_BROADCAST
    je .out
    mov ecx, edi
    xor ecx, [net_ip]
    test ecx, [net_mask]
    jz .out
    mov eax, [net_gw]
.out:
    ret

; arp_resolve_wait(edi = destination IP) -> eax = 1 if the next hop's MAC is
; known (sends requests and waits up to ~1.5 s). Call WITHOUT net_mutex.
arp_resolve_wait:
    push rbx
    push r12
    sub rsp, 8
    call next_hop
    mov ebx, eax
    cmp ebx, IP_BROADCAST
    je .yes
    xor r12d, r12d
.try:
    lea rdi, [net_mutex]
    call mutex_lock
    mov edi, ebx
    call arp_get
    test rax, rax
    jnz .found
    mov eax, r12d
    xor edx, edx
    mov ecx, 5
    div ecx
    test edx, edx
    jnz .nosend
    mov edi, ebx
    call arp_request
.nosend:
    lea rdi, [net_mutex]
    call mutex_unlock
    inc r12d
    cmp r12d, 15
    jae .no
    mov edi, 100
    call thread_sleep_ms
    jmp .try
.found:
    lea rdi, [net_mutex]
    call mutex_unlock
.yes:
    mov eax, 1
    add rsp, 8
    pop r12
    pop rbx
    ret
.no:
    xor eax, eax
    add rsp, 8
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; IPv4
; -----------------------------------------------------------------------------

; ip_output(rdi = pkt, esi = dst, edx = protocol, rcx = L4 length)
;   -> rax = 0 or -errno. Consumes pkt.   [net_mutex held]
ip_output:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    lea r13, [rcx + 20]             ; total length
    lea rdi, [rbx + PKT_IP]
    mov byte [rdi], 0x45
    mov byte [rdi + 1], 0
    mov eax, r13d
    xchg al, ah
    mov [rdi + 2], ax
    inc word [ip_ident]
    mov ax, [ip_ident]
    xchg al, ah
    mov [rdi + 4], ax
    mov word [rdi + 6], 0x0040      ; don't fragment
    mov byte [rdi + 8], 64
    mov [rdi + 9], dl
    mov word [rdi + 10], 0
    mov eax, [net_ip]
    mov [rdi + 12], eax
    mov [rdi + 16], r12d
    mov esi, 20
    xor edx, edx
    call csum_add
    call csum_fold
    mov [rbx + PKT_IP + 10], ax
    ; link-layer destination
    lea rsi, [eth_broadcast]
    cmp r12d, IP_BROADCAST
    je .send
    mov edi, r12d
    call next_hop
    mov r12d, eax
    mov edi, eax
    call arp_get
    test rax, rax
    jz .unresolved
    mov rsi, rax
.send:
    mov rdi, rbx
    mov dx, ETH_P_IP
    mov rcx, r13
    call eth_output
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.unresolved:
    mov edi, r12d
    call arp_request
    mov rdi, rbx
    call kfree
    mov rax, -E_HOSTUNREACH
    pop r13
    pop r12
    pop rbx
    ret

; ip_input(rdi = IP header, rsi = length, rdx = source MAC)
ip_input:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12, rsi
    mov r15, rdx
    cmp r12, 20
    jb .drop
    movzx eax, byte [rbx]
    mov ecx, eax
    shr ecx, 4
    cmp ecx, 4
    jne .drop
    and eax, 15
    shl eax, 2
    cmp eax, 20
    jb .drop
    mov r13, rax                    ; ihl
    movzx eax, word [rbx + 2]
    xchg al, ah
    cmp rax, r12
    ja .drop
    cmp rax, r13
    jb .drop
    mov r14, rax                    ; total length
    mov rdi, rbx
    mov rsi, r13
    xor edx, edx
    call csum_add
    call csum_fold
    test eax, eax
    jnz .drop
    movzx eax, word [rbx + 6]
    and eax, 0xFF3F                 ; MF + fragment offset (memory order)
    jnz .drop
    ; addressed to us?
    mov eax, [rbx + 16]
    cmp eax, IP_BROADCAST
    je .ours
    mov ecx, [net_ip]
    test ecx, ecx
    jz .ours
    cmp eax, ecx
    je .ours
    mov edx, [net_mask]
    not edx
    or ecx, edx
    cmp eax, ecx                    ; subnet broadcast
    jne .drop
.ours:
    ; learn the sender's MAC if it is on our subnet
    mov edi, [rbx + 12]
    mov eax, edi
    xor eax, [net_ip]
    test eax, [net_mask]
    jnz .nolearn
    mov rsi, r15
    call arp_update
.nolearn:
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r14
    movzx eax, byte [rbx + 9]
    cmp eax, IPPROTO_TCP
    je .tcp
    cmp eax, IPPROTO_UDP
    je .udp
    cmp eax, IPPROTO_ICMP
    jne .drop
    call icmp_input
    jmp .drop
.tcp:
    call tcp_input
    jmp .drop
.udp:
    call udp_input
.drop:
    POP_CALLEE
    ret

; pseudo_sum(edi = src, esi = dst, edx = proto, ecx = L4 length)
;   -> eax = partial checksum of the IPv4 pseudo header
pseudo_sum:
    mov eax, edi
    shr eax, 16
    and edi, 0xFFFF
    add eax, edi
    mov edi, esi
    shr edi, 16
    add eax, edi
    and esi, 0xFFFF
    add eax, esi
    shl edx, 8
    add eax, edx
    xchg cl, ch
    and ecx, 0xFFFF
    add eax, ecx
    ret

; -----------------------------------------------------------------------------
; ICMP
; -----------------------------------------------------------------------------

; icmp_input(rdi = IP header, rsi = ihl, rdx = total length)
icmp_input:
    PUSH_CALLEE
    mov rbx, rdi
    lea r12, [rdi + rsi]            ; ICMP header
    mov r13, rdx
    sub r13, rsi                    ; ICMP length
    cmp r13, 8
    jb .out
    mov rdi, r12
    mov rsi, r13
    xor edx, edx
    call csum_add
    call csum_fold
    test eax, eax
    jnz .out
    mov al, [r12]
    cmp al, 8
    je .echo_req
    test al, al
    jnz .out
    ; echo reply: match the outstanding ping
    mov ax, [r12 + 4]
    cmp ax, [ping_id]
    jne .out
    mov ax, [r12 + 6]
    cmp ax, [ping_seq]
    jne .out
    movzx eax, byte [rbx + 8]
    mov [ping_ttl], rax
    call pm_timer_read
    mov [ping_t1], eax
    mov qword [ping_got], 1
    lea rdi, [ping_wq]
    call waitq_wake_all
    jmp .out
.echo_req:
    cmp r13, PKT_SIZE - PKT_L4
    ja .out
    call pkt_alloc
    test rax, rax
    jz .out
    mov r14, rax
    lea rdi, [r14 + PKT_L4]
    mov rsi, r12
    mov rdx, r13
    call memcpy
    mov byte [r14 + PKT_L4], 0      ; echo reply
    mov word [r14 + PKT_L4 + 2], 0
    lea rdi, [r14 + PKT_L4]
    mov rsi, r13
    xor edx, edx
    call csum_add
    call csum_fold
    mov [r14 + PKT_L4 + 2], ax
    mov rdi, r14
    mov esi, [rbx + 12]
    mov edx, IPPROTO_ICMP
    mov rcx, r13
    call ip_output
.out:
    POP_CALLEE
    ret

; icmp_send_echo(edi = dst, esi = id (net order), edx = seq (net order))
;   -> rax = 0 or -errno   [net_mutex held]
icmp_send_echo:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    push rdx
    call pkt_alloc
    pop rdx
    test rax, rax
    jz .nomem
    mov rbx, rax
    lea rdi, [rbx + PKT_L4]
    mov byte [rdi], 8
    mov byte [rdi + 1], 0
    mov word [rdi + 2], 0
    mov [rdi + 4], r13w
    mov [rdi + 6], dx
    ; 56 bytes of payload
    xor ecx, ecx
.fill:
    lea eax, [ecx + 0x20]
    mov [rdi + 8 + rcx], al
    inc ecx
    cmp ecx, 56
    jb .fill
    mov esi, 64
    xor edx, edx
    call csum_add
    call csum_fold
    mov [rbx + PKT_L4 + 2], ax
    mov rdi, rbx
    mov esi, r12d
    mov edx, IPPROTO_ICMP
    mov ecx, 64
    call ip_output
    pop r13
    pop r12
    pop rbx
    ret
.nomem:
    mov rax, -E_NOMEM
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; UDP
; -----------------------------------------------------------------------------

; udp_output(rdi = pkt (data at PKT_L4+8), esi = dst, edx = src port,
;            ecx = dst port, r8 = data length) -> rax = 0/-errno. Consumes pkt.
udp_output:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    lea r13, [r8 + 8]               ; UDP length
    lea rdi, [rbx + PKT_L4]
    xchg dl, dh
    mov [rdi], dx
    xchg cl, ch
    mov [rdi + 2], cx
    mov eax, r13d
    xchg al, ah
    mov [rdi + 4], ax
    mov word [rdi + 6], 0
    mov edi, [net_ip]
    mov esi, r12d
    mov edx, IPPROTO_UDP
    mov ecx, r13d
    call pseudo_sum
    mov edx, eax
    lea rdi, [rbx + PKT_L4]
    mov rsi, r13
    call csum_add
    call csum_fold
    test eax, eax
    jnz .cs
    mov eax, 0xFFFF
.cs:
    mov [rbx + PKT_L4 + 6], ax
    mov rdi, rbx
    mov esi, r12d
    mov edx, IPPROTO_UDP
    mov rcx, r13
    call ip_output
    pop r13
    pop r12
    pop rbx
    ret

; udp_input(rdi = IP header, rsi = ihl, rdx = total length)
udp_input:
    PUSH_CALLEE
    mov rbx, rdi
    lea r12, [rdi + rsi]            ; UDP header
    mov r13, rdx
    sub r13, rsi
    cmp r13, 8
    jb .out
    movzx eax, word [r12 + 4]
    xchg al, ah
    cmp rax, r13
    ja .out
    cmp rax, 8
    jb .out
    mov r13, rax                    ; UDP length
    ; verify checksum if present
    cmp word [r12 + 6], 0
    je .nocsum
    mov edi, [rbx + 12]
    mov esi, [rbx + 16]
    mov edx, IPPROTO_UDP
    mov ecx, r13d
    call pseudo_sum
    mov edx, eax
    mov rdi, r12
    mov rsi, r13
    call csum_add
    call csum_fold
    test eax, eax
    jnz .out
.nocsum:
    inc qword [udp_rx_count]
    movzx eax, word [r12 + 2]       ; destination port
    xchg al, ah
    lea rdi, [r12 + 8]              ; payload
    lea rsi, [r13 - 8]              ; payload length
    mov rdx, rbx                    ; IP header
    cmp eax, 68
    je .dhcp
    cmp eax, 7
    je .echo
    jmp .out
.dhcp:
    call dhcp_input
    jmp .out
.echo:
    ; UDP echo service: send the payload back
    mov r14, rdi
    mov r15, rsi
    cmp r15, PKT_SIZE - PKT_L4 - 8
    ja .out
    call pkt_alloc
    test rax, rax
    jz .out
    mov rbp, rax
    lea rdi, [rbp + PKT_L4 + 8]
    mov rsi, r14
    mov rdx, r15
    call memcpy
    mov rdi, rbp
    mov esi, [rbx + 12]
    mov edx, 7
    movzx ecx, word [r12]
    xchg cl, ch
    mov r8, r15
    call udp_output
.out:
    POP_CALLEE
    ret

; wait_nonzero(rdi = waitq, rsi = address of qword, rdx = timeout ms)
;   -> rax = value (0 on timeout). Call without net_mutex.
wait_nonzero:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rdx
    call ms_to_deadline
    mov r13, rax
.loop:
    mov rax, [r12]
    test rax, rax
    jnz .out
    cmp [ticks], r13
    jae .out
    cli
    mov rdi, rbx
    mov rsi, r13
    call waitq_prepare_timeout
    cmp qword [r12], 0
    jne .cancel
    call schedule_wait
    sti
    jmp .loop
.cancel:
    mov rdi, rbx
    call waitq_cancel
    sti
    jmp .loop
.out:
    POP_CALLEE
    ret

section .rodata
eth_broadcast:  db 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF

section .bss
alignb 8
net_ip:         resd 1
net_mask:       resd 1
net_gw:         resd 1
net_dns:        resd 1
net_lease:      resd 1
arp_next:       resd 1
arp_table:      resb arpent_size * ARP_ENTRIES
ip_ident:       resw 1
alignb 8
ping_got:       resq 1
ping_ttl:       resq 1
ping_t1:        resd 1
ping_id:        resw 1
ping_seq:       resw 1
ping_wq:        resq 2
udp_rx_count:   resq 1

; =============================================================================
; dhcp.asm - DHCP client (DISCOVER -> OFFER -> REQUEST -> ACK)
; =============================================================================
DHCP_DISCOVER       equ 1
DHCP_OFFER          equ 2
DHCP_REQUEST        equ 3
DHCP_ACK            equ 5
DHCP_NAK            equ 6
DHCP_MAGIC          equ 0x63538263      ; 99.130.83.99 in memory order

section .text

; dhcp_configure: obtain an address. Call without net_mutex.
dhcp_configure:
    push rbx
    push r12
    sub rsp, 8
    call net_rand
    mov [dhcp_xid], eax
    xor r12d, r12d                  ; attempt
.attempt:
    inc r12d
    cmp r12d, 5
    ja .fail
    mov qword [dhcp_event], 0
    mov byte [dhcp_state], DHCP_DISCOVER
    mov edi, DHCP_DISCOVER
    call dhcp_send
    lea rdi, [dhcp_wq]
    lea rsi, [dhcp_event]
    mov edx, 2000
    call wait_nonzero
    test rax, rax
    jz .attempt
    mov qword [dhcp_event], 0
    mov byte [dhcp_state], DHCP_REQUEST
    mov edi, DHCP_REQUEST
    call dhcp_send
    lea rdi, [dhcp_wq]
    lea rsi, [dhcp_event]
    mov edx, 2000
    call wait_nonzero
    cmp rax, DHCP_ACK
    jne .attempt
    ; apply
    mov eax, [dhcp_offer_ip]
    mov [net_ip], eax
    mov eax, [dhcp_opt_mask]
    mov [net_mask], eax
    mov eax, [dhcp_opt_router]
    mov [net_gw], eax
    mov eax, [dhcp_opt_dns]
    mov [net_dns], eax
    mov eax, [dhcp_opt_lease]
    bswap eax
    mov [net_lease], eax
    KLOG `dhcp: address %I netmask %I gateway %I dns %I\n`, [net_ip], [net_mask], [net_gw], [net_dns]
    ; announce ourselves (gratuitous ARP)
    lea rdi, [net_mutex]
    call mutex_lock
    mov edi, [net_ip]
    call arp_request
    lea rdi, [net_mutex]
    call mutex_unlock
    add rsp, 8
    pop r12
    pop rbx
    ret
.fail:
    LSTR rdi, `dhcp: no lease obtained\n`
    call kputs
    add rsp, 8
    pop r12
    pop rbx
    ret

; dhcp_send(edi = message type)
dhcp_send:
    push rbx
    push r12
    sub rsp, 8
    mov r12d, edi
    lea rdi, [net_mutex]
    call mutex_lock
    call pkt_alloc
    test rax, rax
    jz .out
    mov rbx, rax
    lea rdi, [rbx + PKT_L4 + 8]
    push rdi
    xor esi, esi
    mov edx, 300
    call memset
    pop rdi
    mov byte [rdi], 1               ; BOOTREQUEST
    mov byte [rdi + 1], 1           ; Ethernet
    mov byte [rdi + 2], 6
    mov eax, [dhcp_xid]
    mov [rdi + 4], eax
    mov word [rdi + 10], 0x0080     ; broadcast flag
    mov eax, [net_mac]
    mov [rdi + 28], eax
    mov ax, [net_mac + 4]
    mov [rdi + 32], ax
    mov dword [rdi + 236], DHCP_MAGIC
    lea rsi, [rdi + 240]
    mov byte [rsi], 53
    mov byte [rsi + 1], 1
    mov [rsi + 2], r12b
    add rsi, 3
    cmp r12d, DHCP_REQUEST
    jne .params
    mov byte [rsi], 50              ; requested IP
    mov byte [rsi + 1], 4
    mov eax, [dhcp_offer_ip]
    mov [rsi + 2], eax
    mov byte [rsi + 6], 54          ; server identifier
    mov byte [rsi + 7], 4
    mov eax, [dhcp_server]
    mov [rsi + 8], eax
    add rsi, 12
.params:
    mov byte [rsi], 55
    mov byte [rsi + 1], 4
    mov dword [rsi + 2], 0x33060301 ; mask, router, dns, lease
    mov byte [rsi + 6], 255
    mov rdi, rbx
    mov esi, IP_BROADCAST
    mov edx, 68
    mov ecx, 67
    mov r8d, 300
    call udp_output
.out:
    lea rdi, [net_mutex]
    call mutex_unlock
    add rsp, 8
    pop r12
    pop rbx
    ret

; dhcp_input(rdi = payload, rsi = length, rdx = IP header)  [net_mutex held]
dhcp_input:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    cmp rsi, 240
    jb .out
    cmp byte [rbx], 2               ; BOOTREPLY
    jne .out
    mov eax, [dhcp_xid]
    cmp [rbx + 4], eax
    jne .out
    cmp dword [rbx + 236], DHCP_MAGIC
    jne .out
    lea r12, [rbx + 240]            ; options
    lea r13, [rbx + rsi]            ; end
    xor ecx, ecx                    ; message type
.opt:
    cmp r12, r13
    jae .parsed
    movzx eax, byte [r12]
    cmp eax, 255
    je .parsed
    test eax, eax
    jnz .notpad
    inc r12
    jmp .opt
.notpad:
    movzx edx, byte [r12 + 1]
    cmp eax, 53
    jne .o1
    movzx ecx, byte [r12 + 2]
    jmp .next
.o1:
    cmp eax, 54
    jne .o2
    mov r8d, [r12 + 2]
    mov [dhcp_server_tmp], r8d
    jmp .next
.o2:
    cmp eax, 1
    jne .o3
    mov r8d, [r12 + 2]
    mov [dhcp_opt_mask], r8d
    jmp .next
.o3:
    cmp eax, 3
    jne .o4
    mov r8d, [r12 + 2]
    mov [dhcp_opt_router], r8d
    jmp .next
.o4:
    cmp eax, 6
    jne .o5
    mov r8d, [r12 + 2]
    mov [dhcp_opt_dns], r8d
    jmp .next
.o5:
    cmp eax, 51
    jne .next
    mov r8d, [r12 + 2]
    mov [dhcp_opt_lease], r8d
.next:
    lea r12, [r12 + rdx + 2]
    jmp .opt
.parsed:
    cmp ecx, DHCP_OFFER
    jne .notoffer
    cmp byte [dhcp_state], DHCP_DISCOVER
    jne .out
    mov eax, [rbx + 16]             ; yiaddr
    mov [dhcp_offer_ip], eax
    mov eax, [dhcp_server_tmp]
    mov [dhcp_server], eax
    jmp .signal
.notoffer:
    cmp byte [dhcp_state], DHCP_REQUEST
    jne .out
    cmp ecx, DHCP_ACK
    je .signal
    cmp ecx, DHCP_NAK
    jne .out
.signal:
    mov [dhcp_event], rcx
    lea rdi, [dhcp_wq]
    call waitq_wake_all
.out:
    pop r13
    pop r12
    pop rbx
    ret

section .bss
alignb 8
dhcp_event:         resq 1
dhcp_wq:            resq 2
dhcp_xid:           resd 1
dhcp_offer_ip:      resd 1
dhcp_server:        resd 1
dhcp_server_tmp:    resd 1
dhcp_opt_mask:      resd 1
dhcp_opt_router:    resd 1
dhcp_opt_dns:       resd 1
dhcp_opt_lease:     resd 1
dhcp_state:         resb 1

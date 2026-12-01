; =============================================================================
; netcmds.asm - network shell commands and services (httpd, tcp echo)
; =============================================================================
section .text

%macro NEED_NET 0
    cmp byte [net_up], 0
    jne %%ok
    LSTR rdi, `network is down\n`
    jmp kputs
%%ok:
%endmacro

CMD "ifconfig", cmd_ifconfig, "show network configuration"
cmd_ifconfig:
    NEED_NET
    lea rax, [net_mac]
    KLOG `eth0: mac %M  ip %I  netmask %I\n`, rax, [net_ip], [net_mask]
    mov eax, [net_lease]
    KLOG `      gateway %I  dns %I  lease %u s\n`, [net_gw], [net_dns], rax
    KLOG `      rx %u packets  tx %u packets  tx drops %u\n`, [net_rx_packets], [net_tx_packets], [net_tx_drops]
    KLOG `      tcp: %u segments in, %u retransmits\n`, [tcp_rx_segs], [tcp_retransmits]
    ret

CMD "dhcp", cmd_dhcp, "request a new DHCP lease"
cmd_dhcp:
    NEED_NET
    jmp dhcp_configure

CMD "arp", cmd_arp, "show ARP cache"
cmd_arp:
    push rbx
    push r12
    sub rsp, 8
    lea rbx, [arp_table]
    xor r12d, r12d
.l:
    mov eax, [rbx + arpent.ip]
    test eax, eax
    jz .n
    lea rcx, [rbx + arpent.mac]
    KLOG `%I  %M\n`, rax, rcx
.n:
    add rbx, arpent_size
    inc r12d
    cmp r12d, ARP_ENTRIES
    jb .l
    add rsp, 8
    pop r12
    pop rbx
    ret

; parse_ip_arg(rsi = argv, edi = index) -> eax = ip, CF on error (prints)
parse_ip_arg:
    mov rdi, [rsi + rdi*8]
    push rdi
    call parse_ip
    pop rsi
    jc .bad
    cmp byte [rdx], 0
    jne .bad
    clc
    ret
.bad:
    LSTR rdi, `bad IP address: %s\n`
    call kprintf
    stc
    ret

CMD "ping", cmd_ping, "ICMP echo: ping <ip> [count]"
cmd_ping:
    NEED_NET
    PUSH_CALLEE
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    cmp r12, 2
    jb .usage
    mov edi, 1
    mov rsi, r13
    call parse_ip_arg
    jc .out
    mov ebx, eax                    ; target
    mov r14d, 4                     ; count
    cmp r12, 3
    jb .resolve
    mov rdi, [r13 + 16]
    call parse_uint
    jc .resolve
    mov r14, rax
.resolve:
    mov edi, ebx
    call arp_resolve_wait
    test eax, eax
    jnz .go
    KLOG `ping: %I unreachable (no ARP reply)\n`, rbx
    jmp .out
.go:
    xor r15d, r15d                  ; received
    xor ebp, ebp                    ; seq
.loop:
    cmp rbp, r14
    jae .summary
    inc ebp
    lea rdi, [net_mutex]
    call mutex_lock
    mov qword [ping_got], 0
    mov word [ping_id], 0x5341      ; "AS"
    mov eax, ebp
    xchg al, ah
    mov [ping_seq], ax
    call pm_timer_read
    mov [rsp], eax                  ; t0
    mov edi, ebx
    movzx esi, word [ping_id]
    movzx edx, word [ping_seq]
    call icmp_send_echo
    lea rdi, [net_mutex]
    call mutex_unlock
    lea rdi, [ping_wq]
    lea rsi, [ping_got]
    mov edx, 1000
    call wait_nonzero
    test rax, rax
    jz .timeout
    inc r15d
    ; elapsed PM timer ticks -> microseconds
    mov eax, [ping_t1]
    sub eax, [rsp]
    cmp dword [pm_timer_bits], 32
    je .w32
    and eax, 0xFFFFFF
.w32:
    mov ecx, 1000000
    mul rcx
    mov ecx, PM_TIMER_HZ
    div rcx
    xor edx, edx
    mov ecx, 1000
    div rcx
    KLOG `64 bytes from %I: icmp_seq=%u ttl=%u time=%u.%03u ms\n`, rbx, rbp, [ping_ttl], rax, rdx
    cmp rbp, r14
    jae .loop
    mov edi, 1000
    call thread_sleep_ms
    jmp .loop
.timeout:
    KLOG `request timeout for icmp_seq %u\n`, rbp
    jmp .loop
.summary:
    KLOG `--- %I: %u transmitted, %u received ---\n`, rbx, r14, r15
    jmp .out
.usage:
    LSTR rdi, `usage: ping <ip> [count]\n`
    call kputs
.out:
    add rsp, 8
    POP_CALLEE
    ret

CMD "udpsend", cmd_udpsend, "send UDP datagram: udpsend <ip> <port> <text>"
cmd_udpsend:
    NEED_NET
    PUSH_CALLEE
    sub rsp, 8
    cmp rdi, 4
    jb .usage
    mov r12, rdi
    mov r13, rsi
    mov edi, 1
    call parse_ip_arg
    jc .out
    mov ebx, eax
    mov rdi, [r13 + 16]
    call parse_uint
    jc .usage
    mov r14, rax                    ; port
    ; text = argv[3..] joined
    mov rdi, r12
    lea rsi, [r13 + 8]              ; shift so join_args starts at argv[3]
    dec rdi
    call join_args
    mov r15, rax
    mov edi, ebx
    call arp_resolve_wait
    lea rdi, [net_mutex]
    call mutex_lock
    call pkt_alloc
    mov rbp, rax
    lea rdi, [rbp + PKT_L4 + 8]
    lea rsi, [shell_buf]
    mov rdx, r15
    call memcpy
    mov rdi, rbp
    mov esi, ebx
    mov edx, 40000
    mov ecx, r14d
    mov r8, r15
    call udp_output
    push rax
    lea rdi, [net_mutex]
    call mutex_unlock
    pop rax
    test rax, rax
    js .err
    KLOG `sent %u bytes to %I:%u\n`, r15, rbx, r14
    jmp .out
.err:
    LSTR rdi, `udpsend: host unreachable\n`
    call kputs
    jmp .out
.usage:
    LSTR rdi, `usage: udpsend <ip> <port> <text>\n`
    call kputs
.out:
    add rsp, 8
    POP_CALLEE
    ret

CMD "netstat", cmd_netstat, "list TCP connections"
cmd_netstat:
    push rbx
    push r12
    sub rsp, 8
    KLOG `local   remote                 state        rx bytes   tx bytes\n`
    lea rbx, [tcp_table]
    xor r12d, r12d
.l:
    cmp qword [rbx + tcb.in_use], 0
    je .n
    mov rax, [rbx + tcb.state]
    mov rax, [tcp_state_names + rax*8]
    KLOG `%-7u %I:%-6u `, [rbx + tcb.lport], [rbx + tcb.rip], [rbx + tcb.rport]
    KLOG `%-12s %-10u %u\n`, rax, [rbx + tcb.rx_bytes], [rbx + tcb.tx_bytes]
.n:
    add rbx, tcb_size
    inc r12d
    cmp r12d, TCP_MAX
    jb .l
    add rsp, 8
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; HTTP server
; -----------------------------------------------------------------------------
CMD "httpd", cmd_httpd, "start the HTTP server on port 80 (serves ext2 files)"
cmd_httpd:
    NEED_NET
    cmp byte [httpd_running], 0
    jne .already
    mov byte [httpd_running], 1
    lea rdi, [httpd_main]
    mov esi, 80
    LSTR rdx, "httpd"
    call thread_create
    LSTR rdi, `httpd: listening on port 80\n`
    jmp kputs
.already:
    LSTR rdi, `httpd: already running\n`
    jmp kputs

; httpd_main(rdi = port)
httpd_main:
    push rbx
    push r12
    sub rsp, 8
    call tcp_listen
    cmp rax, -4096                  ; pointer or -errno
    ja .fail
    mov rbx, rax
.loop:
    mov rdi, rbx
    call tcp_accept
    cmp rax, -4096                  ; pointer or -errno
    ja .loop
    mov rsi, rax
    lea rdi, [httpd_conn]
    LSTR rdx, "http-conn"
    call thread_create
    test rax, rax
    jnz .loop
    ; could not create a thread: drop the connection
    jmp .loop
.fail:
    LSTR rdi, `httpd: cannot listen\n`
    call kputs
    mov byte [httpd_running], 0
    add rsp, 8
    pop r12
    pop rbx
    ret

; httpd_conn(rdi = tcb): serve one request
HTTP_BUF equ 4096
httpd_conn:
    PUSH_CALLEE
    sub rsp, INODE_BUF + 520
    ; [rsp] inode, [rsp+128] header text (384), [rsp+512] request length
    mov rbx, rdi
    mov edi, HTTP_BUF
    call kmalloc
    mov r12, rax
    ; read the request head
    xor r13d, r13d
.read:
    cmp r13, HTTP_BUF - 1
    jae .parse
    mov rdi, rbx
    lea rsi, [r12 + r13]
    mov rdx, HTTP_BUF - 1
    sub rdx, r13
    call tcp_recv
    test rax, rax
    jle .parse
    add r13, rax
    mov byte [r12 + r13], 0
    ; end of headers?
    mov rcx, r13
    cmp rcx, 4
    jb .read
    xor ecx, ecx
.scan:
    lea rax, [rcx + 4]
    cmp rax, r13
    ja .read
    cmp dword [r12 + rcx], 0x0A0D0A0D
    je .parse
    inc rcx
    jmp .scan
.parse:
    mov byte [r12 + r13], 0
    cmp dword [r12], 'GET '
    jne .bad
    lea r14, [r12 + 4]              ; path
    mov rcx, r14
.pend:
    mov al, [rcx]
    test al, al
    jz .pdone
    cmp al, ' '
    je .pdone
    cmp al, '?'
    je .pdone
    cmp al, 13
    je .pdone
    inc rcx
    jmp .pend
.pdone:
    mov byte [rcx], 0
    cmp word [r14], '/'             ; "/" + NUL
    jne .lookup
    lea r14, [http_index]
.lookup:
    mov rdi, r14
    mov esi, EXT2_ROOT_INO
    call fs_lookup
    test rax, rax
    js .notfound
    mov r15, rax
    mov edi, eax
    mov rsi, rsp
    call fs_stat
    movzx eax, word [rsp + I_MODE]
    and eax, S_IFMT
    cmp eax, S_IFREG
    jne .notfound
    ; content type by extension
    mov rdi, r14
    call http_ctype
    mov rcx, rax
    lea rdi, [rsp + INODE_BUF]
    LSTR rsi, `HTTP/1.0 200 OK\r\nServer: asm-os\r\nContent-Type: %s\r\nContent-Length: %u\r\nConnection: close\r\n\r\n`
    mov rdx, rcx
    mov ecx, [rsp + I_SIZE]
    call ksprintf
    mov rdi, rbx
    lea rsi, [rsp + INODE_BUF]
    mov rdx, rax
    call tcp_send
    test rax, rax
    js .close
    ; body
    xor ebp, ebp                    ; offset
.body:
    mov edi, r15d
    mov rsi, rbp
    mov rdx, r12
    mov ecx, HTTP_BUF
    call fs_read
    test rax, rax
    jle .close
    add rbp, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call tcp_send
    test rax, rax
    js .close
    jmp .body
.notfound:
    lea rsi, [http_404]
    jmp .canned
.bad:
    lea rsi, [http_400]
.canned:
    mov rdi, rsi
    push rsi
    call strlen
    pop rsi
    mov rdi, rbx
    mov rdx, rax
    call tcp_send
.close:
    mov rdi, rbx
    call tcp_close
    mov rdi, r12
    call kfree
    lock inc qword [httpd_requests]
    add rsp, INODE_BUF + 520
    POP_CALLEE
    ret

; http_ctype(rdi = path) -> rax = MIME type string
http_ctype:
    push rbx
    mov rbx, rdi
    call strlen
    lea rcx, [rbx + rax]
    lea rax, [ct_octet]
    cmp rcx, rbx
    je .out
.find:
    dec rcx
    cmp rcx, rbx
    jb .out
    cmp byte [rcx], '.'
    jne .find
    inc rcx
    mov eax, [rcx]
    cmp eax, 'html'
    je .html
    and eax, 0xFFFFFF
    cmp eax, 'txt'
    je .txt
    lea rax, [ct_octet]
    jmp .out
.html:
    lea rax, [ct_html]
    jmp .out
.txt:
    lea rax, [ct_text]
.out:
    pop rbx
    ret

; -----------------------------------------------------------------------------
; TCP echo service (port 7)
; -----------------------------------------------------------------------------
CMD "tcpecho", cmd_tcpecho, "start TCP echo server on port 7"
cmd_tcpecho:
    NEED_NET
    cmp byte [echo_running], 0
    jne .already
    mov byte [echo_running], 1
    lea rdi, [echo_main]
    mov esi, 7
    LSTR rdx, "tcpecho"
    call thread_create
    LSTR rdi, `tcpecho: listening on port 7\n`
    jmp kputs
.already:
    LSTR rdi, `tcpecho: already running\n`
    jmp kputs

echo_main:
    push rbx
    call tcp_listen
    cmp rax, -4096                  ; pointer or -errno
    ja .out
    mov rbx, rax
.loop:
    mov rdi, rbx
    call tcp_accept
    cmp rax, -4096                  ; pointer or -errno
    ja .loop
    mov rsi, rax
    lea rdi, [echo_conn]
    LSTR rdx, "echo-conn"
    call thread_create
    jmp .loop
.out:
    pop rbx
    ret

echo_conn:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov edi, 2048
    call kmalloc
    mov r12, rax
.loop:
    mov rdi, rbx
    mov rsi, r12
    mov edx, 2048
    call tcp_recv
    test rax, rax
    jle .done
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call tcp_send
    test rax, rax
    jns .loop
.done:
    mov rdi, rbx
    call tcp_close
    mov rdi, r12
    call kfree
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; HTTP client (active open)
; -----------------------------------------------------------------------------
CMD "http", cmd_http, "HTTP GET: http <ip> [port] [path]"
cmd_http:
    NEED_NET
    PUSH_CALLEE
    sub rsp, 264
    cmp rdi, 2
    jb .usage
    mov r12, rdi
    mov r13, rsi
    mov edi, 1
    call parse_ip_arg
    jc .out
    mov ebx, eax
    mov r14d, 80
    LSTR r15, "/"
    cmp r12, 3
    jb .connect
    mov rdi, [r13 + 16]
    call parse_uint
    jc .connect
    mov r14, rax
    cmp r12, 4
    jb .connect
    mov r15, [r13 + 24]
.connect:
    mov edi, ebx
    mov esi, r14d
    call tcp_connect
    cmp rax, -4096                  ; pointer or -errno
    ja .err
    mov rbp, rax
    mov rdi, rsp
    LSTR rsi, `GET %s HTTP/1.0\r\nHost: %I\r\nUser-Agent: asm-os\r\n\r\n`
    mov rdx, r15
    mov ecx, ebx
    call ksprintf
    mov rdi, rbp
    mov rsi, rsp
    mov rdx, rax
    call tcp_send
.recv:
    mov rdi, rbp
    mov rsi, rsp
    mov edx, 255
    call tcp_recv
    test rax, rax
    jle .done
    mov byte [rsp + rax], 0
    LSTR rdi, "%s"
    mov rsi, rsp
    call kprintf
    jmp .recv
.done:
    mov rdi, rbp
    call tcp_close
    mov edi, 10
    call kputc
    jmp .out
.err:
    call fs_strerror
    KLOG `http: %s\n`, rax
    jmp .out
.usage:
    LSTR rdi, `usage: http <ip> [port] [path]\n`
    call kputs
.out:
    add rsp, 264
    POP_CALLEE
    ret

section .rodata
http_index:     db "/index.html", 0
http_404:       db "HTTP/1.0 404 Not Found", 13, 10, "Content-Type: text/plain", 13, 10
                db "Connection: close", 13, 10, 13, 10, "404 not found", 10, 0
http_400:       db "HTTP/1.0 400 Bad Request", 13, 10, "Connection: close", 13, 10, 13, 10, 0
ct_html:        db "text/html", 0
ct_text:        db "text/plain", 0
ct_octet:       db "application/octet-stream", 0

section .bss
alignb 8
httpd_requests: resq 1
httpd_running:  resb 1
echo_running:   resb 1

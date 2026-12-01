; =============================================================================
; netdev.asm - virtio-net driver, packet buffers and the network thread
;
; Packet buffer layout (PKT_SIZE bytes, kmalloc'd):
;   +0   virtio_net_hdr (12 bytes, zero)
;   +12  Ethernet header (14)
;   +26  IPv4 header (20)
;   +46  L4 header (UDP 8 / ICMP 8 / TCP 20-24) and payload
;
; All protocol state is protected by net_mutex. The network thread holds it
; while processing received frames and timers; applications take it around
; socket operations and never block while holding it.
; =============================================================================
PKT_SIZE            equ 2048
PKT_ETH             equ 12
PKT_IP              equ 26
PKT_L4              equ 46
VNET_HDR            equ 12
NET_RX_BUFS         equ 128
VNET_F_MAC          equ 1 << 5

ETH_P_IP            equ 0x0008      ; 0x0800 in network order (as u16 LE)
ETH_P_ARP           equ 0x0608      ; 0x0806

section .text

; net_init: probe virtio-net, start the network thread, run DHCP
net_init:
    push rbx
    mov edi, VIRTIO_VENDOR
    mov esi, 0x1041
    call pci_find
    test rax, rax
    jnz .found
    mov edi, VIRTIO_VENDOR
    mov esi, 0x1000
    call pci_find
    test rax, rax
    jz .nodev
.found:
    mov rbx, rax
    lea rdi, [net_vdev]
    mov rsi, rbx
    mov edx, VNET_F_MAC
    call virtio_init
    jc .fail
    test eax, VNET_F_MAC
    jz .nomac
    mov rsi, [net_vdev + vdev.devcfg]
    mov eax, [rsi]
    mov [net_mac], eax
    mov ax, [rsi + 4]
    mov [net_mac + 4], ax
    jmp .mac_ok
.nomac:
    ; locally administered fallback
    mov dword [net_mac], 0x00534102
    mov word [net_mac + 4], 0x0101
.mac_ok:
    ; queue 0 = rx (MSI-X entry 0), queue 1 = tx (no interrupt needed)
    lea rdi, [net_vdev]
    xor esi, esi
    lea rdx, [net_irq]
    xor ecx, ecx
    call virtio_setup_irq
    mov edx, eax
    lea rdi, [net_vdev]
    xor esi, esi
    mov ecx, 256
    call virtio_vq_setup
    test rax, rax
    jz .fail
    mov [net_rxq], rax
    lea rdi, [net_vdev]
    mov esi, 1
    mov edx, 0xFFFF
    mov ecx, 256
    call virtio_vq_setup
    test rax, rax
    jz .fail
    mov [net_txq], rax
    lea rdi, [net_vdev]
    call virtio_driver_ok
    ; post receive buffers
    xor ebx, ebx
.post:
    mov edi, PKT_SIZE
    call kmalloc
    test rax, rax
    jz .posted
    mov rdi, rax
    call net_rx_post
    inc ebx
    cmp ebx, NET_RX_BUFS
    jb .post
.posted:
    lea rax, [net_mac]
    KLOG `virtio-net: MAC %M\n`, rax
    mov byte [net_up], 1
    lea rdi, [net_thread]
    xor esi, esi
    LSTR rdx, "net"
    call thread_create
    mov [net_thread_ptr], rax
    call dhcp_configure
    pop rbx
    ret
.nodev:
    LSTR rdi, `virtio-net: no device\n`
    call kputs
    pop rbx
    ret
.fail:
    LSTR rdi, `virtio-net: init failed\n`
    call kputs
    pop rbx
    ret

; net_rx_post(rdi = buffer): give a receive buffer to the device
net_rx_post:
    push rbx
    sub rsp, sg_size
    mov rbx, rdi
    call virt_to_phys
    mov [rsp + sg.addr], rax
    mov dword [rsp + sg.len], PKT_SIZE
    mov dword [rsp + sg.write], 1
    mov rdi, [net_rxq]
    mov rsi, rsp
    mov edx, 1
    mov rcx, rbx
    call vq_add
    cmp rax, -1
    jne .ok
    mov rdi, rbx
    call kfree
.ok:
    add rsp, sg_size
    pop rbx
    ret

; net_irq: receive interrupt -> wake the network thread
net_irq:
    lea rdi, [net_wq]
    jmp waitq_wake_all

; pkt_alloc -> rax = packet buffer with zeroed headers (0 on OOM)
pkt_alloc:
    mov edi, PKT_SIZE
    call kmalloc
    test rax, rax
    jz .out
    mov rdi, rax
    mov rdx, rax
    xor eax, eax
    mov ecx, (PKT_L4 + 64) / 8
    rep stosq
    mov rax, rdx
.out:
    ret

; net_tx_reap: free transmitted buffers
net_tx_reap:
.l:
    mov rdi, [net_txq]
    call vq_get_used
    jc .out
    mov rdi, rax
    call kfree
    jmp .l
.out:
    ret

; eth_output(rdi = pkt, rsi = dst MAC ptr, dx = ethertype (net order),
;            rcx = L3 length). Consumes the packet.
eth_output:
    push rbx
    push r12
    sub rsp, sg_size + 8
    mov rbx, rdi
    mov r12, rcx
    mov eax, [rsi]
    mov [rbx + PKT_ETH], eax
    mov ax, [rsi + 4]
    mov [rbx + PKT_ETH + 4], ax
    mov eax, [net_mac]
    mov [rbx + PKT_ETH + 6], eax
    mov ax, [net_mac + 4]
    mov [rbx + PKT_ETH + 10], ax
    mov [rbx + PKT_ETH + 12], dx
    call net_tx_reap
    mov rdi, rbx
    call virt_to_phys
    mov [rsp + sg.addr], rax
    lea rax, [r12 + VNET_HDR + 14]
    cmp eax, VNET_HDR + 60          ; pad to minimum frame size
    jae .len
    mov eax, VNET_HDR + 60
.len:
    mov [rsp + sg.len], eax
    mov dword [rsp + sg.write], 0
    mov rdi, [net_txq]
    mov rsi, rsp
    mov edx, 1
    mov rcx, rbx
    call vq_add
    cmp rax, -1
    jne .sent
    inc qword [net_tx_drops]
    mov rdi, rbx
    call kfree
    jmp .out
.sent:
    inc qword [net_tx_packets]
.out:
    add rsp, sg_size + 8
    pop r12
    pop rbx
    ret

; net_thread: process received frames and protocol timers
net_thread:
    push rbx
    push r12
    sub rsp, 8
.loop:
    lea rdi, [net_mutex]
    call mutex_lock
.rx:
    mov rdi, [net_rxq]
    call vq_get_used
    jc .rx_done
    mov rbx, rax                    ; buffer
    mov r12, rdx                    ; length incl. virtio header
    inc qword [net_rx_packets]
    sub r12, VNET_HDR
    jbe .repost
    lea rdi, [rbx + VNET_HDR]
    mov rsi, r12
    call eth_input
.repost:
    mov rdi, rbx
    call net_rx_post
    jmp .rx
.rx_done:
    mov rax, [ticks]
    cmp rax, [net_last_tick]
    je .notimer
    mov [net_last_tick], rax
    call tcp_timer
.notimer:
    lea rdi, [net_mutex]
    call mutex_unlock
    ; sleep until a frame arrives or the next tick
    cli
    lea rdi, [net_wq]
    mov rsi, [ticks]
    add rsi, 1
    call waitq_prepare_timeout
    mov rdi, [net_rxq]
    call vq_has_used
    test eax, eax
    jnz .cancel
    call schedule_wait
    sti
    jmp .loop
.cancel:
    lea rdi, [net_wq]
    call waitq_cancel
    sti
    jmp .loop

; vq_has_used(rdi = vq) -> eax = 1 if the device returned buffers
vq_has_used:
    mov rdx, [rdi + vq.used]
    movzx eax, word [rdx + 2]
    cmp ax, [rdi + vq.last_used]
    setne al
    movzx eax, al
    ret

; net_rand -> eax = pseudo-random 32 bits
net_rand:
    rdtsc
    mov ecx, [net_seed]
    imul ecx, ecx, 1103515245
    add ecx, 12345
    xor eax, ecx
    rol ecx, 7
    add ecx, eax
    mov [net_seed], ecx
    ret

; csum_add(rdi = buf, rsi = len, edx = initial sum) -> eax = 32-bit sum
; (16-bit words in memory order; fold with csum_fold)
csum_add:
    mov eax, edx
.l:
    cmp rsi, 2
    jb .tail
    movzx ecx, word [rdi]
    add eax, ecx
    adc eax, 0
    add rdi, 2
    sub rsi, 2
    jmp .l
.tail:
    test rsi, rsi
    jz .out
    movzx ecx, byte [rdi]
    add eax, ecx
    adc eax, 0
.out:
    ret

; csum_fold(eax = sum) -> eax = final 16-bit checksum (memory order)
csum_fold:
    mov ecx, eax
    shr ecx, 16
    and eax, 0xFFFF
    add eax, ecx
    mov ecx, eax
    shr ecx, 16
    add eax, ecx
    not eax
    and eax, 0xFFFF
    ret

section .data
align 8
net_seed:       dd 0x12345678

section .bss
alignb 8
net_vdev:       resb vdev_size
net_rxq:        resq 1
net_txq:        resq 1
net_mutex:      resb mutex_size
net_wq:         resq 2
net_thread_ptr: resq 1
net_last_tick:  resq 1
net_rx_packets: resq 1
net_tx_packets: resq 1
net_tx_drops:   resq 1
net_mac:        resb 8
net_up:         resb 1

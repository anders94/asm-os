; =============================================================================
; ext2.asm - ext2 filesystem (revision 0/1, no journal), read and write
;
; Supports direct, single and double indirect blocks (files up to 64 MiB with
; 1 KiB blocks), directories with or without the filetype feature, block and
; inode allocation with bitmap/group/superblock accounting kept consistent so
; that `e2fsck -f` stays clean.
;
; Internal functions assume fs_mutex is held; the public fs_* wrappers in
; vfs.asm take it. Inodes are handled as 128-byte buffers (INODE_BUF).
; =============================================================================
EXT2_MAGIC          equ 0xEF53
EXT2_ROOT_INO       equ 2
INODE_BUF           equ 128
EXT2_NDIR           equ 12

; superblock offsets
SB_INODES           equ 0
SB_BLOCKS           equ 4
SB_FREE_BLOCKS      equ 12
SB_FREE_INODES      equ 16
SB_FIRST_DATA       equ 20
SB_LOG_BS           equ 24
SB_BPG              equ 32
SB_IPG              equ 40
SB_MTIME            equ 44
SB_WTIME            equ 48
SB_MAGIC            equ 56
SB_STATE            equ 58
SB_REV              equ 76
SB_FIRST_INO        equ 84
SB_INODE_SIZE       equ 88
SB_INCOMPAT         equ 96
SB_RO_COMPAT        equ 100

; group descriptor offsets (32 bytes each)
BG_BLOCK_BITMAP     equ 0
BG_INODE_BITMAP     equ 4
BG_INODE_TABLE      equ 8
BG_FREE_BLOCKS      equ 12
BG_FREE_INODES      equ 14
BG_USED_DIRS        equ 16

; inode offsets
I_MODE              equ 0
I_UID               equ 2
I_SIZE              equ 4
I_ATIME             equ 8
I_CTIME             equ 12
I_MTIME             equ 16
I_DTIME             equ 20
I_GID               equ 24
I_LINKS             equ 26
I_BLOCKS            equ 28
I_FLAGS             equ 32
I_BLOCK             equ 40

S_IFMT              equ 0xF000
S_IFDIR             equ 0x4000
S_IFREG             equ 0x8000

FT_REG              equ 1
FT_DIR              equ 2

INCOMPAT_FILETYPE   equ 0x2

section .text

; -----------------------------------------------------------------------------
; mount
; -----------------------------------------------------------------------------

; gpt_find_linux -> rax = first LBA of the first Linux filesystem partition,
;   0 if none
gpt_find_linux:
    PUSH_CALLEE
    mov edi, 512
    call kmalloc
    mov rbx, rax
    mov edi, 1
    mov esi, 1
    mov rdx, rbx
    xor ecx, ecx
    call blk_rw
    test rax, rax
    jnz .none
    mov rax, 'EFI PART'
    cmp [rbx], rax
    jne .none
    mov r12, [rbx + 72]             ; entries LBA
    mov r13d, [rbx + 80]            ; count
    mov r14d, [rbx + 84]            ; entry size
    xor r15d, r15d                  ; entry index
    mov rbp, -1                     ; sector currently in buffer
.entry:
    cmp r15d, r13d
    jae .none
    cmp r15d, 128
    jae .none
    mov eax, r15d
    imul eax, r14d
    mov ecx, eax
    shr eax, 9
    and ecx, 511
    push rcx
    add rax, r12
    cmp rax, rbp
    je .loaded
    mov rbp, rax
    mov rdi, rax
    mov esi, 1
    mov rdx, rbx
    xor ecx, ecx
    call blk_rw
.loaded:
    pop rcx
    lea rdi, [rbx + rcx]
    lea rsi, [gpt_linux_guid]
    mov edx, 16
    push rdi
    call memcmp
    pop rdi
    test eax, eax
    jnz .next
    mov rax, [rdi + 32]
    push rax
    mov rdi, rbx
    call kfree
    pop rax
    POP_CALLEE
    ret
.next:
    inc r15d
    jmp .entry
.none:
    mov rdi, rbx
    call kfree
    xor eax, eax
    POP_CALLEE
    ret

; ext2_mount -> CF=1 on failure
ext2_mount:
    PUSH_CALLEE
    call gpt_find_linux
    test rax, rax
    jz .nopart
    mov [fs_part_lba], rax
    mov edi, 1024
    call kmalloc
    mov [fs_sb], rax
    mov rdi, [fs_part_lba]
    add rdi, 2
    mov esi, 2
    mov rdx, [fs_sb]
    xor ecx, ecx
    call blk_rw
    test rax, rax
    jnz .bad
    mov rbx, [fs_sb]
    cmp word [rbx + SB_MAGIC], EXT2_MAGIC
    jne .bad
    mov ecx, [rbx + SB_LOG_BS]
    add ecx, 10
    mov [fs_bs_shift], rcx
    mov eax, 1
    shl eax, cl
    mov [fs_bs], rax
    shr eax, 9
    mov [fs_spb], rax
    mov rax, [fs_bs]
    shr eax, 2
    mov [fs_ptrs], rax
    mov eax, [rbx + SB_BPG]
    mov [fs_bpg], rax
    mov eax, [rbx + SB_IPG]
    mov [fs_ipg], rax
    mov eax, [rbx + SB_FIRST_DATA]
    mov [fs_fdb], rax
    mov eax, [rbx + SB_BLOCKS]
    mov [fs_nblocks], rax
    mov qword [fs_isz], 128
    mov qword [fs_first_ino], 11
    cmp dword [rbx + SB_REV], 0
    je .rev0
    movzx eax, word [rbx + SB_INODE_SIZE]
    mov [fs_isz], rax
    mov eax, [rbx + SB_FIRST_INO]
    mov [fs_first_ino], rax
    ; features
    mov eax, [rbx + SB_INCOMPAT]
    test eax, ~INCOMPAT_FILETYPE
    jnz .features
    and eax, INCOMPAT_FILETYPE
    mov [fs_filetype], al
    mov eax, [rbx + SB_RO_COMPAT]
    test eax, ~3                    ; sparse_super, large_file only
    jnz .features
.rev0:
    ; groups
    mov rax, [fs_nblocks]
    sub rax, [fs_fdb]
    add rax, [fs_bpg]
    dec rax
    xor edx, edx
    div qword [fs_bpg]
    mov [fs_ngroups], rax
    shl rax, 5                      ; *32 bytes
    add rax, [fs_bs]
    dec rax
    mov rcx, [fs_bs_shift]
    shr rax, cl
    mov [fs_bgdt_blocks], rax
    mov rax, [fs_fdb]
    inc rax
    mov [fs_bgdt_block], rax
    mov rdi, [fs_bgdt_blocks]
    mov rcx, [fs_bs_shift]
    shl rdi, cl
    call kmalloc
    mov [fs_bgdt], rax
    mov rdi, [fs_bgdt_block]
    imul rdi, [fs_spb]
    add rdi, [fs_part_lba]
    mov rsi, [fs_bgdt_blocks]
    imul rsi, [fs_spb]
    mov rdx, [fs_bgdt]
    xor ecx, ecx
    call blk_rw
    test rax, rax
    jnz .bad
    mov rdi, [fs_bs]
    call bcache_init
    mov byte [fs_mounted], 1
    mov rbx, [fs_sb]
    mov eax, [rbx + SB_BLOCKS]
    mov ecx, [rbx + SB_FREE_BLOCKS]
    mov edx, [rbx + SB_INODES]
    mov r8d, [rbx + SB_FREE_INODES]
    KLOG `ext2: %u blocks of %u bytes (%u free), `, rax, [fs_bs], rcx
    KLOG `%u inodes (%u free), %u groups\n`, rdx, r8, [fs_ngroups]
    POP_CALLEE
    clc
    ret
.nopart:
    LSTR rdi, `ext2: no Linux partition in GPT\n`
    call kputs
    jmp .fail
.features:
    LSTR rdi, `ext2: unsupported filesystem features\n`
    call kputs
    jmp .fail
.bad:
    LSTR rdi, `ext2: bad superblock\n`
    call kputs
.fail:
    POP_CALLEE
    stc
    ret

; ext2_write_meta: write superblock and group descriptor table
ext2_write_meta:
    call fs_now
    mov rcx, [fs_sb]
    mov [rcx + SB_WTIME], eax
    mov rdi, [fs_part_lba]
    add rdi, 2
    mov esi, 2
    mov rdx, [fs_sb]
    mov ecx, 1
    call blk_rw
    mov rdi, [fs_bgdt_block]
    imul rdi, [fs_spb]
    add rdi, [fs_part_lba]
    mov rsi, [fs_bgdt_blocks]
    imul rsi, [fs_spb]
    mov rdx, [fs_bgdt]
    mov ecx, 1
    jmp blk_rw

; -----------------------------------------------------------------------------
; inodes
; -----------------------------------------------------------------------------

; ext2_inode_loc(edi = ino) -> rax = block, rdx = byte offset in block
ext2_inode_loc:
    lea eax, [edi - 1]
    xor edx, edx
    div qword [fs_ipg]              ; rax = group, rdx = index
    shl rax, 5
    add rax, [fs_bgdt]
    mov r8d, [rax + BG_INODE_TABLE]
    mov rax, rdx
    imul rax, [fs_isz]              ; byte offset in table
    mov rdx, rax
    mov rcx, [fs_bs_shift]
    shr rax, cl
    add rax, r8
    mov rcx, [fs_bs]
    dec rcx
    and rdx, rcx
    ret

; ext2_read_inode(edi = ino, rsi = buf) -> rax = 0 or -E_IO
ext2_read_inode:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rsi
    call ext2_inode_loc
    mov rbx, rdx
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .err
    lea rsi, [rax + rbx]
    mov rdi, r12
    mov edx, INODE_BUF
    call memcpy
    xor eax, eax
    add rsp, 8
    pop r12
    pop rbx
    ret
.err:
    mov rax, -E_IO
    add rsp, 8
    pop r12
    pop rbx
    ret

; ext2_write_inode(edi = ino, rsi = buf) -> rax = 0 or -E_IO
ext2_write_inode:
    push rbx
    push r12
    push r13
    mov r12, rsi
    call ext2_inode_loc
    mov rbx, rdx
    mov r13, rax
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .err
    lea rdi, [rax + rbx]
    mov rsi, r12
    mov edx, INODE_BUF
    call memcpy
    mov rdi, r13
    call bcache_write
    pop r13
    pop r12
    pop rbx
    ret
.err:
    mov rax, -E_IO
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; block / inode allocation
; -----------------------------------------------------------------------------

; bitmap_find_clear(rdi = bitmap, rsi = nbits) -> rax = bit index or -1
bitmap_find_clear:
    xor eax, eax
.l:
    cmp rax, rsi
    jae .none
    test rax, 7
    jnz .bit
    mov rcx, rax
    shr rcx, 3
    cmp byte [rdi + rcx], 0xFF
    jne .bit
    add rax, 8
    jmp .l
.bit:
    bt [rdi], rax
    jnc .found
    inc rax
    jmp .l
.none:
    mov rax, -1
.found:
    ret

; ext2_alloc_block -> rax = new zeroed block number, 0 if the disk is full
ext2_alloc_block:
    PUSH_CALLEE
    xor ebx, ebx                    ; group
.group:
    cmp rbx, [fs_ngroups]
    jae .full
    mov r12, rbx
    shl r12, 5
    add r12, [fs_bgdt]
    cmp word [r12 + BG_FREE_BLOCKS], 0
    je .next
    ; bits in this group
    mov r13, [fs_bpg]
    mov rax, rbx
    imul rax, r13
    add rax, [fs_fdb]
    mov rcx, [fs_nblocks]
    sub rcx, rax
    cmp rcx, r13
    jae .nb
    mov r13, rcx
.nb:
    mov r14d, [r12 + BG_BLOCK_BITMAP]
    mov rdi, r14
    call bcache_get
    test rax, rax
    jz .full
    mov rbp, rax
    mov rdi, rax
    mov rsi, r13
    call bitmap_find_clear
    cmp rax, -1
    je .next
    mov r15, rax
    bts [rbp], r15
    mov rdi, r14
    call bcache_write
    dec word [r12 + BG_FREE_BLOCKS]
    mov rax, [fs_sb]
    dec dword [rax + SB_FREE_BLOCKS]
    call ext2_write_meta
    ; block number
    mov rax, rbx
    imul rax, [fs_bpg]
    add rax, [fs_fdb]
    add rax, r15
    mov r15, rax
    mov rdi, rax
    call bcache_get_zero
    mov rdi, r15
    call bcache_write
    mov rax, r15
    POP_CALLEE
    ret
.next:
    inc rbx
    jmp .group
.full:
    xor eax, eax
    POP_CALLEE
    ret

; ext2_free_block(rdi = block)
ext2_free_block:
    push rbx
    push r12
    push r13
    test rdi, rdi
    jz .out
    mov rax, rdi
    sub rax, [fs_fdb]
    xor edx, edx
    div qword [fs_bpg]
    mov r13, rdx                    ; bit
    mov r12, rax
    shl r12, 5
    add r12, [fs_bgdt]
    mov ebx, [r12 + BG_BLOCK_BITMAP]
    mov rdi, rbx
    call bcache_get
    test rax, rax
    jz .out
    btr [rax], r13
    jnc .out                        ; already free: don't touch counters
    mov rdi, rbx
    call bcache_write
    inc word [r12 + BG_FREE_BLOCKS]
    mov rax, [fs_sb]
    inc dword [rax + SB_FREE_BLOCKS]
    call ext2_write_meta
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ext2_alloc_inode(edi = 1 if directory) -> rax = inode number, 0 if none
ext2_alloc_inode:
    PUSH_CALLEE
    mov r15d, edi
    xor ebx, ebx
.group:
    cmp rbx, [fs_ngroups]
    jae .full
    mov r12, rbx
    shl r12, 5
    add r12, [fs_bgdt]
    cmp word [r12 + BG_FREE_INODES], 0
    je .next
    mov r14d, [r12 + BG_INODE_BITMAP]
    mov rdi, r14
    call bcache_get
    test rax, rax
    jz .full
    mov rbp, rax
    mov rdi, rax
    mov rsi, [fs_ipg]
    call bitmap_find_clear
    cmp rax, -1
    je .next
    mov r13, rax
    ; never hand out reserved inodes
    mov rax, rbx
    imul rax, [fs_ipg]
    add rax, r13
    inc rax
    cmp rax, [fs_first_ino]
    jae .ok
    bts [rbp], r13                  ; mark the stray reserved bit and retry
    jmp .group
.ok:
    bts [rbp], r13
    push rax
    mov rdi, r14
    call bcache_write
    dec word [r12 + BG_FREE_INODES]
    test r15d, r15d
    jz .notdir
    inc word [r12 + BG_USED_DIRS]
.notdir:
    mov rax, [fs_sb]
    dec dword [rax + SB_FREE_INODES]
    call ext2_write_meta
    pop rax
    POP_CALLEE
    ret
.next:
    inc rbx
    jmp .group
.full:
    xor eax, eax
    POP_CALLEE
    ret

; ext2_free_inode(edi = ino, esi = 1 if directory)
ext2_free_inode:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r14d, esi
    lea eax, [edi - 1]
    xor edx, edx
    div qword [fs_ipg]
    mov r13, rdx
    mov r12, rax
    shl r12, 5
    add r12, [fs_bgdt]
    mov ebx, [r12 + BG_INODE_BITMAP]
    mov rdi, rbx
    call bcache_get
    test rax, rax
    jz .out
    btr [rax], r13
    jnc .out
    mov rdi, rbx
    call bcache_write
    inc word [r12 + BG_FREE_INODES]
    test r14d, r14d
    jz .notdir
    dec word [r12 + BG_USED_DIRS]
.notdir:
    mov rax, [fs_sb]
    inc dword [rax + SB_FREE_INODES]
    call ext2_write_meta
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; block mapping
; -----------------------------------------------------------------------------

; add_iblocks(rdi = inode buf): account one more fs block in i_blocks
add_iblocks:
    mov rax, [fs_spb]
    add [rdi + I_BLOCKS], eax
    ret

; slot_get(rdi = inode buf, rsi = pointer-holder block (0 = inode i_block),
;          rdx = index, ecx = alloc) -> rax = block (0 = hole / no space)
slot_get:
    PUSH_CALLEE
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, ecx
    test r12, r12
    jnz .ind
    mov eax, [rbx + I_BLOCK + r13*4]
    test eax, eax
    jnz .out
    test r14d, r14d
    jz .out
    call ext2_alloc_block
    test rax, rax
    jz .out
    mov [rbx + I_BLOCK + r13*4], eax
    mov rbp, rax
    mov rdi, rbx
    call add_iblocks
    mov rax, rbp
    jmp .out
.ind:
    mov rdi, r12
    call bcache_get
    test rax, rax
    jz .out
    mov eax, [rax + r13*4]
    test eax, eax
    jnz .out
    test r14d, r14d
    jz .out
    call ext2_alloc_block
    test rax, rax
    jz .out
    mov rbp, rax
    mov rdi, rbx
    call add_iblocks
    mov rdi, r12
    call bcache_get
    test rax, rax
    jz .ioerr
    mov [rax + r13*4], ebp
    mov rdi, r12
    call bcache_write
    mov rax, rbp
    jmp .out
.ioerr:
    xor eax, eax
.out:
    POP_CALLEE
    ret

; ext2_bmap(rdi = inode buf, rsi = file block, edx = alloc) -> rax = block
ext2_bmap:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    cmp r12, EXT2_NDIR
    jae .indirect
    mov rdi, rbx
    xor esi, esi
    mov rdx, r12
    mov ecx, r13d
    call slot_get
    jmp .out
.indirect:
    sub r12, EXT2_NDIR
    cmp r12, [fs_ptrs]
    jae .double
    mov rdi, rbx
    xor esi, esi
    mov edx, 12
    mov ecx, r13d
    call slot_get
    test rax, rax
    jz .out
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    mov ecx, r13d
    call slot_get
    jmp .out
.double:
    sub r12, [fs_ptrs]
    mov rax, [fs_ptrs]
    imul rax, rax
    cmp r12, rax
    jae .toobig
    mov rdi, rbx
    xor esi, esi
    mov edx, 13
    mov ecx, r13d
    call slot_get
    test rax, rax
    jz .out
    push rax
    mov rax, r12
    xor edx, edx
    div qword [fs_ptrs]
    mov r12, rdx                    ; second level index
    mov rdx, rax
    pop rsi
    mov rdi, rbx
    mov ecx, r13d
    call slot_get
    test rax, rax
    jz .out
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    mov ecx, r13d
    call slot_get
    jmp .out
.toobig:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; file data
; -----------------------------------------------------------------------------

; ext2_read(rdi = inode buf, rsi = offset, rdx = dst, rcx = len) -> rax = bytes
ext2_read:
    PUSH_CALLEE
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov eax, [rbx + I_SIZE]
    cmp r12, rax
    jae .eof
    sub rax, r12
    cmp r14, rax
    jbe .lenok
    mov r14, rax
.lenok:
    mov [rsp], r14                  ; total
.loop:
    test r14, r14
    jz .done
    mov rcx, [fs_bs_shift]
    mov rsi, r12
    shr rsi, cl
    mov rbp, [fs_bs]
    dec rbp
    and rbp, r12                    ; offset within block
    mov r15, [fs_bs]
    sub r15, rbp
    cmp r15, r14
    jbe .chunk
    mov r15, r14
.chunk:
    mov rdi, rbx
    xor edx, edx
    call ext2_bmap
    test rax, rax
    jz .hole
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .ioerr
    lea rsi, [rax + rbp]
    mov rdi, r13
    mov rdx, r15
    call memcpy
    jmp .adv
.hole:
    mov rdi, r13
    xor esi, esi
    mov rdx, r15
    call memset
.adv:
    add r13, r15
    add r12, r15
    sub r14, r15
    jmp .loop
.done:
    mov rax, [rsp]
    add rsp, 8
    POP_CALLEE
    ret
.eof:
    xor eax, eax
    add rsp, 8
    POP_CALLEE
    ret
.ioerr:
    mov rax, -E_IO
    add rsp, 8
    POP_CALLEE
    ret

; ext2_write(rdi = ino, rsi = inode buf, rdx = offset, rcx = src, r8 = len)
;   -> rax = bytes written or -errno. Writes the inode back.
ext2_write:
    PUSH_CALLEE
    sub rsp, 24
    mov [rsp], rdi                  ; ino
    mov [rsp + 8], r8               ; total
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
.loop:
    test r14, r14
    jz .done
    mov rcx, [fs_bs_shift]
    mov rsi, r12
    shr rsi, cl
    mov rbp, [fs_bs]
    dec rbp
    and rbp, r12
    mov r15, [fs_bs]
    sub r15, rbp
    cmp r15, r14
    jbe .chunk
    mov r15, r14
.chunk:
    mov rdi, rbx
    mov edx, 1
    call ext2_bmap
    test rax, rax
    jz .nospace
    mov [rsp + 16], rax
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .ioerr
    lea rdi, [rax + rbp]
    mov rsi, r13
    mov rdx, r15
    call memcpy
    mov rdi, [rsp + 16]
    call bcache_write
    add r13, r15
    add r12, r15
    sub r14, r15
    mov eax, [rbx + I_SIZE]
    cmp r12, rax
    jbe .loop
    mov [rbx + I_SIZE], r12d
    jmp .loop
.done:
    call fs_now
    mov [rbx + I_MTIME], eax
    mov [rbx + I_CTIME], eax
    mov rdi, [rsp]
    mov rsi, rbx
    call ext2_write_inode
    mov rax, [rsp + 8]
    add rsp, 24
    POP_CALLEE
    ret
.nospace:
    mov rdi, [rsp]
    mov rsi, rbx
    call ext2_write_inode
    mov rax, -E_NOSPC
    add rsp, 24
    POP_CALLEE
    ret
.ioerr:
    mov rax, -E_IO
    add rsp, 24
    POP_CALLEE
    ret

; free_indirect(rdi = block, esi = level (1 = entries are data blocks))
free_indirect:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    xor r13d, r13d
.l:
    cmp r13, [fs_ptrs]
    jae .done
    mov rdi, rbx
    call bcache_get
    test rax, rax
    jz .done
    mov edi, [rax + r13*4]
    test edi, edi
    jz .n
    cmp r12d, 1
    je .leaf
    mov esi, r12d
    dec esi
    call free_indirect
    jmp .n
.leaf:
    call ext2_free_block
.n:
    inc r13
    jmp .l
.done:
    mov rdi, rbx
    call ext2_free_block
    pop r13
    pop r12
    pop rbx
    ret

; ext2_truncate(edi = ino, rsi = inode buf): free all data, size 0
ext2_truncate:
    push rbx
    push r12
    push r13
    mov r13d, edi
    mov rbx, rsi
    xor r12d, r12d
.direct:
    mov edi, [rbx + I_BLOCK + r12*4]
    call ext2_free_block
    mov dword [rbx + I_BLOCK + r12*4], 0
    inc r12d
    cmp r12d, EXT2_NDIR
    jb .direct
    mov edi, [rbx + I_BLOCK + 12*4]
    test edi, edi
    jz .nosingle
    mov esi, 1
    call free_indirect
.nosingle:
    mov edi, [rbx + I_BLOCK + 13*4]
    test edi, edi
    jz .nodouble
    mov esi, 2
    call free_indirect
.nodouble:
    mov edi, [rbx + I_BLOCK + 14*4]
    test edi, edi
    jz .notriple
    mov esi, 3
    call free_indirect
.notriple:
    mov dword [rbx + I_BLOCK + 12*4], 0
    mov dword [rbx + I_BLOCK + 13*4], 0
    mov dword [rbx + I_BLOCK + 14*4], 0
    mov dword [rbx + I_SIZE], 0
    mov dword [rbx + I_BLOCKS], 0
    call fs_now
    mov [rbx + I_MTIME], eax
    mov [rbx + I_CTIME], eax
    mov edi, r13d
    mov rsi, rbx
    call ext2_write_inode
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; directories
; -----------------------------------------------------------------------------

; dir_lookup(rdi = dir inode buf, rsi = name, rdx = len) -> rax = ino or 0
dir_lookup:
    PUSH_CALLEE
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d                  ; file block
.block:
    mov eax, [rbx + I_SIZE]
    mov rcx, [fs_bs_shift]
    shr rax, cl
    cmp r14, rax
    jae .none
    mov rdi, rbx
    mov rsi, r14
    xor edx, edx
    call ext2_bmap
    test rax, rax
    jz .nextblock
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .none
    mov r15, rax
    xor ebp, ebp                    ; offset
.entry:
    cmp rbp, [fs_bs]
    jae .nextblock
    lea rdi, [r15 + rbp]
    movzx eax, word [rdi + 4]
    cmp eax, 8
    jb .nextblock
    mov [rsp], rax
    cmp dword [rdi], 0
    je .skip
    movzx eax, byte [rdi + 6]
    cmp rax, r13
    jne .skip
    add rdi, 8
    mov rsi, r12
    mov rdx, r13
    call memcmp
    test eax, eax
    jnz .skip
    mov eax, [r15 + rbp]
    add rsp, 8
    POP_CALLEE
    ret
.skip:
    add rbp, [rsp]
    jmp .entry
.nextblock:
    inc r14
    jmp .block
.none:
    xor eax, eax
    add rsp, 8
    POP_CALLEE
    ret

; dir_set_entry(rdi = entry, rsi = name, rdx = len, rcx = ino, r8d = ftype)
; (rec_len is not touched)
dir_set_entry:
    mov [rdi], ecx
    mov [rdi + 6], dl
    xor eax, eax
    cmp byte [fs_filetype], 0
    je .noft
    mov eax, r8d
.noft:
    mov [rdi + 7], al
    add rdi, 8
    jmp memcpy

; dir_add(rdi = dir ino, rsi = dir inode buf, rdx = name, rcx = len,
;         r8 = child ino, r9d = file type) -> rax = 0 or -errno
dir_add:
    PUSH_CALLEE
    sub rsp, 40
    mov [rsp], rdi                  ; dir ino
    mov [rsp + 8], r8               ; child
    mov [rsp + 16], r9              ; type
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    ; needed = align4(8 + len)
    lea rax, [r13 + 8 + 3]
    and rax, ~3
    mov [rsp + 24], rax
    xor r14d, r14d                  ; file block
.block:
    mov eax, [rbx + I_SIZE]
    mov rcx, [fs_bs_shift]
    shr rax, cl
    cmp r14, rax
    jae .append
    mov rdi, rbx
    mov rsi, r14
    xor edx, edx
    call ext2_bmap
    test rax, rax
    jz .nextblock
    mov [rsp + 32], rax             ; disk block
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .ioerr
    mov r15, rax
    xor ebp, ebp
.entry:
    cmp rbp, [fs_bs]
    jae .nextblock
    lea rdi, [r15 + rbp]
    movzx ecx, word [rdi + 4]       ; rec_len
    cmp ecx, 8
    jb .nextblock
    xor eax, eax                    ; used size of this entry
    cmp dword [rdi], 0
    je .have_used
    movzx eax, byte [rdi + 6]
    add eax, 8 + 3
    and eax, ~3
.have_used:
    mov edx, ecx
    sub edx, eax                    ; slack
    cmp rdx, [rsp + 24]
    jb .skip
    ; fits here
    test eax, eax
    jz .reuse
    ; split: shrink current to its used size, new entry after it
    mov [rdi + 4], ax
    add rdi, rax
    mov [rdi + 4], dx
.reuse:
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rsp + 8]
    mov r8, [rsp + 16]
    call dir_set_entry
    mov rdi, [rsp + 32]
    call bcache_write
    jmp .ok
.skip:
    add rbp, rcx
    jmp .entry
.nextblock:
    inc r14
    jmp .block
.append:
    ; new directory block at file block r14
    mov rdi, rbx
    mov rsi, r14
    mov edx, 1
    call ext2_bmap
    test rax, rax
    jz .nospace
    mov [rsp + 32], rax
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .ioerr
    mov rdi, rax
    mov rcx, [fs_bs]
    mov [rdi + 4], cx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rsp + 8]
    mov r8, [rsp + 16]
    call dir_set_entry
    mov rdi, [rsp + 32]
    call bcache_write
    mov rax, [fs_bs]
    add [rbx + I_SIZE], eax
.ok:
    call fs_now
    mov [rbx + I_MTIME], eax
    mov [rbx + I_CTIME], eax
    mov rdi, [rsp]
    mov rsi, rbx
    call ext2_write_inode
    xor eax, eax
    add rsp, 40
    POP_CALLEE
    ret
.nospace:
    mov rax, -E_NOSPC
    add rsp, 40
    POP_CALLEE
    ret
.ioerr:
    mov rax, -E_IO
    add rsp, 40
    POP_CALLEE
    ret

; dir_remove(rdi = dir ino, rsi = dir inode buf, rdx = name, rcx = len)
;   -> rax = removed inode number, 0 if not found
dir_remove:
    PUSH_CALLEE
    sub rsp, 24
    mov [rsp], rdi
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    xor r14d, r14d
.block:
    mov eax, [rbx + I_SIZE]
    mov rcx, [fs_bs_shift]
    shr rax, cl
    cmp r14, rax
    jae .none
    mov rdi, rbx
    mov rsi, r14
    xor edx, edx
    call ext2_bmap
    test rax, rax
    jz .nextblock
    mov [rsp + 8], rax
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .none
    mov r15, rax
    xor ebp, ebp
    mov qword [rsp + 16], -1        ; previous entry offset
.entry:
    cmp rbp, [fs_bs]
    jae .nextblock
    lea rdi, [r15 + rbp]
    movzx ecx, word [rdi + 4]
    cmp ecx, 8
    jb .nextblock
    cmp dword [rdi], 0
    je .skip
    movzx eax, byte [rdi + 6]
    cmp rax, r13
    jne .skip
    push rcx
    push rdi
    add rdi, 8
    mov rsi, r12
    mov rdx, r13
    call memcmp
    pop rdi
    pop rcx
    test eax, eax
    jnz .skip
    ; found
    mov eax, [rdi]
    push rax
    mov rdx, [rsp + 16 + 8]
    cmp rdx, -1
    je .first
    add [r15 + rdx + 4], cx         ; merge into previous
    jmp .written
.first:
    mov dword [rdi], 0
.written:
    mov rdi, [rsp + 8 + 8]
    call bcache_write
    mov rdi, rbx
    call fs_now
    mov [rbx + I_MTIME], eax
    mov [rbx + I_CTIME], eax
    mov rdi, [rsp + 8]
    mov rsi, rbx
    call ext2_write_inode
    pop rax
    add rsp, 24
    POP_CALLEE
    ret
.skip:
    mov [rsp + 16], rbp
    add rbp, rcx
    jmp .entry
.nextblock:
    inc r14
    jmp .block
.none:
    xor eax, eax
    add rsp, 24
    POP_CALLEE
    ret

; dir_is_empty(rdi = dir inode buf) -> rax = 1 if only "." and ".."
dir_is_empty:
    PUSH_CALLEE
    mov rbx, rdi
    xor r14d, r14d
.block:
    mov eax, [rbx + I_SIZE]
    mov rcx, [fs_bs_shift]
    shr rax, cl
    cmp r14, rax
    jae .empty
    mov rdi, rbx
    mov rsi, r14
    xor edx, edx
    call ext2_bmap
    test rax, rax
    jz .next
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .empty
    mov r15, rax
    xor ebp, ebp
.entry:
    cmp rbp, [fs_bs]
    jae .next
    lea rdi, [r15 + rbp]
    movzx ecx, word [rdi + 4]
    cmp ecx, 8
    jb .next
    cmp dword [rdi], 0
    je .skip
    movzx eax, byte [rdi + 6]
    cmp eax, 1
    jne .two
    cmp byte [rdi + 8], '.'
    je .skip
    jmp .notempty
.two:
    cmp eax, 2
    jne .notempty
    cmp word [rdi + 8], '..'
    je .skip
    jmp .notempty
.skip:
    add rbp, rcx
    jmp .entry
.next:
    inc r14
    jmp .block
.empty:
    mov eax, 1
    POP_CALLEE
    ret
.notempty:
    xor eax, eax
    POP_CALLEE
    ret

; dir_name_of(rdi = dir inode buf, esi = child ino, rdx = out buf (256))
;   -> rax = 1 if found (name copied, NUL-terminated)
dir_name_of:
    PUSH_CALLEE
    sub rsp, 24
    mov rbx, rdi
    mov r12d, esi
    mov r13, rdx
    xor r14d, r14d
.block:
    mov eax, [rbx + I_SIZE]
    mov rcx, [fs_bs_shift]
    shr rax, cl
    cmp r14, rax
    jae .none
    mov rdi, rbx
    mov rsi, r14
    xor edx, edx
    call ext2_bmap
    test rax, rax
    jz .next
    mov rdi, rax
    call bcache_get
    test rax, rax
    jz .none
    mov r15, rax
    xor ebp, ebp
.entry:
    cmp rbp, [fs_bs]
    jae .next
    lea rdi, [r15 + rbp]
    movzx ecx, word [rdi + 4]
    cmp ecx, 8
    jb .next
    cmp [rdi], r12d
    jne .skip
    movzx eax, byte [rdi + 6]
    cmp eax, 1
    jne .copy
    cmp byte [rdi + 8], '.'
    je .skip
.copy:
    cmp eax, 2
    jne .copy2
    cmp word [rdi + 8], '..'
    je .skip
.copy2:
    lea rsi, [rdi + 8]
    mov rdx, rax
    mov rdi, r13
    push rdx
    call memcpy
    pop rdx
    mov byte [r13 + rdx], 0
    mov eax, 1
    add rsp, 24
    POP_CALLEE
    ret
.skip:
    add rbp, rcx
    jmp .entry
.next:
    inc r14
    jmp .block
.none:
    xor eax, eax
    add rsp, 24
    POP_CALLEE
    ret

section .rodata
gpt_linux_guid: db 0xAF, 0x3D, 0xC6, 0x0F, 0x83, 0x84, 0x72, 0x47
                db 0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4

section .bss
alignb 8
fs_part_lba:    resq 1
fs_bs:          resq 1
fs_bs_shift:    resq 1
fs_spb:         resq 1
fs_ptrs:        resq 1
fs_bpg:         resq 1
fs_ipg:         resq 1
fs_isz:         resq 1
fs_fdb:         resq 1
fs_first_ino:   resq 1
fs_nblocks:     resq 1
fs_ngroups:     resq 1
fs_sb:          resq 1
fs_bgdt:        resq 1
fs_bgdt_block:  resq 1
fs_bgdt_blocks: resq 1
fs_mounted:     resb 1
fs_filetype:    resb 1

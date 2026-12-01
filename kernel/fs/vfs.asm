; =============================================================================
; vfs.asm - path resolution and the locked public filesystem API
;   Every fs_* function takes fs_mutex for its whole duration.
;   Paths are absolute or relative to a cwd inode. Errors are -errno.
; =============================================================================
PATH_MAX            equ 256

section .text

; fs_now -> eax = seconds since the epoch
fs_now:
    call uptime_ms
    xor edx, edx
    mov ecx, 1000
    div rcx
    add rax, [boot_unix_time]
    ret

; path_walk(rdi = path, rsi = start ino) -> rax = ino or -errno
path_walk:
    PUSH_CALLEE
    sub rsp, INODE_BUF + 8
    mov rbx, rdi
    mov r12, rsi
    cmp byte [rbx], '/'
    jne .loop
    mov r12d, EXT2_ROOT_INO
.loop:
    cmp byte [rbx], '/'
    jne .comp
    inc rbx
    jmp .loop
.comp:
    cmp byte [rbx], 0
    je .done
    mov r13, rbx                    ; name start
.scan:
    mov al, [rbx]
    test al, al
    jz .have
    cmp al, '/'
    je .have
    inc rbx
    jmp .scan
.have:
    mov r14, rbx
    sub r14, r13                    ; len
    cmp r14, 255
    ja .toolong
    mov edi, r12d
    mov rsi, rsp
    call ext2_read_inode
    test rax, rax
    jnz .err
    movzx eax, word [rsp + I_MODE]
    and eax, S_IFMT
    cmp eax, S_IFDIR
    jne .notdir
    mov rdi, rsp
    mov rsi, r13
    mov rdx, r14
    call dir_lookup
    test rax, rax
    jz .noent
    mov r12, rax
    jmp .loop
.done:
    mov rax, r12
    jmp .out
.toolong:
    mov rax, -E_NAMETOOLONG
    jmp .out
.notdir:
    mov rax, -E_NOTDIR
    jmp .out
.noent:
    mov rax, -E_NOENT
.err:
.out:
    add rsp, INODE_BUF + 8
    POP_CALLEE
    ret

; path_parent(rdi = path, rsi = cwd)
;   -> rax = parent dir ino or -errno, rdx = last component, rcx = its length
path_parent:
    PUSH_CALLEE
    sub rsp, PATH_MAX + 8
    mov rbx, rdi
    mov r12, rsi
    call strlen
    mov r13, rax                    ; end
.strip:
    cmp r13, 1
    jbe .stripped
    cmp byte [rbx + r13 - 1], '/'
    jne .stripped
    dec r13
    jmp .strip
.stripped:
    ; last '/' before end
    mov r14, r13
.find:
    test r14, r14
    jz .noslash
    cmp byte [rbx + r14 - 1], '/'
    je .slash
    dec r14
    jmp .find
.noslash:
    ; parent is cwd, name is [0, r13)
    mov rax, r12
    mov rdx, rbx
    mov rcx, r13
    jmp .check
.slash:
    ; prefix [0, r14) (keep "/" for root)
    mov rcx, r14
    cmp rcx, PATH_MAX - 1
    jae .toolong
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, rcx
    call memcpy
    mov byte [rsp + r14], 0
    mov rdi, rsp
    mov rsi, r12
    call path_walk
    lea rdx, [rbx + r14]
    mov rcx, r13
    sub rcx, r14
.check:
    test rcx, rcx
    jz .inval
    cmp rcx, 255
    ja .toolong
    jmp .out
.inval:
    mov rax, -E_INVAL
    jmp .out
.toolong:
    mov rax, -E_NAMETOOLONG
.out:
    add rsp, PATH_MAX + 8
    POP_CALLEE
    ret

; is_dot_name(rdx = name, rcx = len) -> ZF=1 if "." or ".."
is_dot_name:
    cmp rcx, 1
    jne .two
    cmp byte [rdx], '.'
    ret
.two:
    cmp rcx, 2
    jne .no
    cmp word [rdx], '..'
    ret
.no:
    or ecx, ecx                     ; ZF=0 (len != 0)
    ret

%macro FS_LOCK 0
    lea rdi, [fs_mutex]
    call mutex_lock
%endmacro
%macro FS_UNLOCK 0
    push rax
    lea rdi, [fs_mutex]
    call mutex_unlock
    pop rax
%endmacro

; fs_lookup(rdi = path, rsi = cwd) -> rax = ino or -errno
fs_lookup:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    FS_LOCK
    mov rdi, rbx
    mov rsi, r12
    call path_walk
    FS_UNLOCK
    add rsp, 8
    pop r12
    pop rbx
    ret

; fs_stat(edi = ino, rsi = inode buf) -> rax = 0 or -errno
fs_stat:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    mov r12, rsi
    FS_LOCK
    mov edi, ebx
    mov rsi, r12
    call ext2_read_inode
    FS_UNLOCK
    add rsp, 8
    pop r12
    pop rbx
    ret

; fs_read(edi = ino, rsi = offset, rdx = buf, rcx = len) -> rax = bytes/-errno
fs_read:
    PUSH_CALLEE
    sub rsp, INODE_BUF + 8
    mov ebx, edi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    FS_LOCK
    mov edi, ebx
    mov rsi, rsp
    call ext2_read_inode
    test rax, rax
    jnz .out
    mov rdi, rsp
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    call ext2_read
.out:
    FS_UNLOCK
    add rsp, INODE_BUF + 8
    POP_CALLEE
    ret

; create_node(rdi = parent ino, rsi = name, rdx = len, ecx = 1 for dir,
;             r8 = out inode buf) -> rax = new ino or -errno   [locked]
create_node:
    PUSH_CALLEE
    sub rsp, INODE_BUF + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, ecx
    mov r15, r8
    ; parent must be a directory without this name
    mov edi, ebx
    mov rsi, rsp
    call ext2_read_inode
    test rax, rax
    jnz .out
    movzx eax, word [rsp + I_MODE]
    and eax, S_IFMT
    cmp eax, S_IFDIR
    jne .notdir
    mov rdi, rsp
    mov rsi, r12
    mov rdx, r13
    call dir_lookup
    test rax, rax
    jnz .exists
    mov edi, r14d
    call ext2_alloc_inode
    test rax, rax
    jz .nospace
    mov rbp, rax
    ; fresh inode
    mov rdi, r15
    xor esi, esi
    mov edx, INODE_BUF
    call memset
    call fs_now
    mov [r15 + I_ATIME], eax
    mov [r15 + I_CTIME], eax
    mov [r15 + I_MTIME], eax
    mov word [r15 + I_MODE], S_IFREG | 0o644
    mov word [r15 + I_LINKS], 1
    test r14d, r14d
    jz .file
    mov word [r15 + I_MODE], S_IFDIR | 0o755
    mov word [r15 + I_LINKS], 2
    ; "." and ".." in the first block
    mov rdi, r15
    xor esi, esi
    mov edx, 1
    call ext2_bmap
    test rax, rax
    jz .nospace_free
    mov [rsp + INODE_BUF], rax
    mov rdi, rax
    call bcache_get
    mov rdi, rax
    mov word [rdi + 4], 12
    LSTR rsi, "."
    mov edx, 1
    mov rcx, rbp
    mov r8d, FT_DIR
    push rdi
    call dir_set_entry
    pop rdi
    add rdi, 12
    mov rax, [fs_bs]
    sub rax, 12
    mov [rdi + 4], ax
    LSTR rsi, ".."
    mov edx, 2
    mov rcx, rbx
    mov r8d, FT_DIR
    call dir_set_entry
    mov rdi, [rsp + INODE_BUF]
    call bcache_write
    mov rax, [fs_bs]
    mov [r15 + I_SIZE], eax
    ; parent gains a link (the child's "..")
    inc word [rsp + I_LINKS]
    mov edi, ebx
    mov rsi, rsp
    call ext2_write_inode
.file:
    mov edi, ebp
    mov rsi, r15
    call ext2_write_inode
    ; enter into parent (re-read: parent inode may have changed above)
    mov edi, ebx
    mov rsi, rsp
    call ext2_read_inode
    mov rdi, rbx
    mov rsi, rsp
    mov rdx, r12
    mov rcx, r13
    mov r8, rbp
    mov r9d, FT_REG
    test r14d, r14d
    jz .ft
    mov r9d, FT_DIR
.ft:
    call dir_add
    test rax, rax
    jnz .out
    mov rax, rbp
    jmp .out
.nospace_free:
    mov edi, ebp
    mov esi, r14d
    call ext2_free_inode
.nospace:
    mov rax, -E_NOSPC
    jmp .out
.exists:
    mov rax, -E_EXIST
    jmp .out
.notdir:
    mov rax, -E_NOTDIR
.out:
    add rsp, INODE_BUF + 8
    POP_CALLEE
    ret

; fs_write_file(rdi = path, rsi = cwd, rdx = data, rcx = len, r8d = append)
;   Creates the file if needed; truncates unless append. -> rax 0/-errno
fs_write_file:
    PUSH_CALLEE
    sub rsp, INODE_BUF + 24
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15d, r8d
    FS_LOCK
    mov rdi, rbx
    mov rsi, r12
    call path_walk
    test rax, rax
    jns .exists
    cmp rax, -E_NOENT
    jne .out
    ; create
    mov rdi, rbx
    mov rsi, r12
    call path_parent
    test rax, rax
    js .out
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    xor ecx, ecx
    mov r8, rsp
    call create_node
    test rax, rax
    js .out
    mov rbp, rax
    jmp .write
.exists:
    mov rbp, rax
    mov edi, eax
    mov rsi, rsp
    call ext2_read_inode
    test rax, rax
    jnz .out
    movzx eax, word [rsp + I_MODE]
    and eax, S_IFMT
    cmp eax, S_IFDIR
    je .isdir
    test r15d, r15d
    jnz .write
    mov edi, ebp
    mov rsi, rsp
    call ext2_truncate
.write:
    mov edi, ebp
    mov rsi, rsp
    mov edx, [rsp + I_SIZE]         ; offset: end of file
    mov rcx, r13
    mov r8, r14
    call ext2_write
    test rax, rax
    js .out
    xor eax, eax
    jmp .out
.isdir:
    mov rax, -E_ISDIR
.out:
    FS_UNLOCK
    add rsp, INODE_BUF + 24
    POP_CALLEE
    ret

; fs_mkdir(rdi = path, rsi = cwd) -> rax = 0 or -errno
fs_mkdir:
    PUSH_CALLEE
    sub rsp, INODE_BUF + 8
    mov rbx, rdi
    mov r12, rsi
    FS_LOCK
    mov rdi, rbx
    mov rsi, r12
    call path_parent
    test rax, rax
    js .out
    call is_dot_name
    je .exists
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov ecx, 1
    mov r8, rsp
    call create_node
    test rax, rax
    js .out
    xor eax, eax
    jmp .out
.exists:
    mov rax, -E_EXIST
.out:
    FS_UNLOCK
    add rsp, INODE_BUF + 8
    POP_CALLEE
    ret

; fs_remove(rdi = path, rsi = cwd, edx = 1 for rmdir) -> rax = 0 or -errno
fs_remove:
    PUSH_CALLEE
    sub rsp, 2 * INODE_BUF + 24
    mov rbx, rdi
    mov r12, rsi
    mov r15d, edx
    FS_LOCK
    mov rdi, rbx
    mov rsi, r12
    call path_parent
    test rax, rax
    js .out
    call is_dot_name
    je .inval
    mov r13, rax                    ; parent ino
    mov [rsp + 2 * INODE_BUF], rdx  ; name
    mov [rsp + 2 * INODE_BUF + 8], rcx
    ; parent inode -> buf A (rsp)
    mov edi, r13d
    mov rsi, rsp
    call ext2_read_inode
    test rax, rax
    jnz .out
    mov rdi, rsp
    mov rsi, [rsp + 2 * INODE_BUF]
    mov rdx, [rsp + 2 * INODE_BUF + 8]
    call dir_lookup
    test rax, rax
    jz .noent
    mov r14, rax                    ; child ino
    ; child inode -> buf B
    mov edi, r14d
    lea rsi, [rsp + INODE_BUF]
    call ext2_read_inode
    movzx eax, word [rsp + INODE_BUF + I_MODE]
    and eax, S_IFMT
    cmp eax, S_IFDIR
    sete al
    movzx eax, al
    cmp eax, r15d
    je .kind_ok
    test r15d, r15d
    jz .isdir
    mov rax, -E_NOTDIR
    jmp .out
.kind_ok:
    test r15d, r15d
    jz .unlink
    lea rdi, [rsp + INODE_BUF]
    call dir_is_empty
    test rax, rax
    jz .notempty
.unlink:
    mov rdi, r13
    mov rsi, rsp
    mov rdx, [rsp + 2 * INODE_BUF]
    mov rcx, [rsp + 2 * INODE_BUF + 8]
    call dir_remove
    test r15d, r15d
    jz .file
    ; directory: parent loses the ".." link, child is freed outright
    mov edi, r13d
    mov rsi, rsp
    call ext2_read_inode
    dec word [rsp + I_LINKS]
    mov edi, r13d
    mov rsi, rsp
    call ext2_write_inode
    mov word [rsp + INODE_BUF + I_LINKS], 0
    jmp .free
.file:
    dec word [rsp + INODE_BUF + I_LINKS]
    cmp word [rsp + INODE_BUF + I_LINKS], 0
    je .free
    mov edi, r14d
    lea rsi, [rsp + INODE_BUF]
    call ext2_write_inode
    xor eax, eax
    jmp .out
.free:
    mov edi, r14d
    lea rsi, [rsp + INODE_BUF]
    call ext2_truncate
    call fs_now
    mov [rsp + INODE_BUF + I_DTIME], eax
    mov word [rsp + INODE_BUF + I_LINKS], 0
    mov edi, r14d
    lea rsi, [rsp + INODE_BUF]
    call ext2_write_inode
    mov edi, r14d
    mov esi, r15d
    call ext2_free_inode
    xor eax, eax
    jmp .out
.inval:
    mov rax, -E_INVAL
    jmp .out
.noent:
    mov rax, -E_NOENT
    jmp .out
.isdir:
    mov rax, -E_ISDIR
    jmp .out
.notempty:
    mov rax, -E_NOTEMPTY
.out:
    FS_UNLOCK
    add rsp, 2 * INODE_BUF + 24
    POP_CALLEE
    ret

; fs_list(rdi = path, rsi = cwd) -> rax = 0 or -errno; prints a listing
fs_list:
    PUSH_CALLEE
    sub rsp, 2 * INODE_BUF + 280
    ; [rsp] dir inode, [rsp+128] child inode, [rsp+256] name buf (256)
    ; [rsp+512] file block
    mov rbx, rdi
    mov r12, rsi
    FS_LOCK
    mov rdi, rbx
    mov rsi, r12
    call path_walk
    test rax, rax
    js .out
    mov edi, eax
    mov rsi, rsp
    call ext2_read_inode
    test rax, rax
    jnz .out
    movzx eax, word [rsp + I_MODE]
    and eax, S_IFMT
    cmp eax, S_IFDIR
    jne .notdir
    mov qword [rsp + 512], 0
.block:
    mov eax, [rsp + I_SIZE]
    mov rcx, [fs_bs_shift]
    shr rax, cl
    cmp [rsp + 512], rax
    jae .done
    mov rdi, rsp
    mov rsi, [rsp + 512]
    xor edx, edx
    call ext2_bmap
    test rax, rax
    jz .nextblock
    mov r13, rax                    ; disk block
    xor ebp, ebp
.entry:
    cmp rbp, [fs_bs]
    jae .nextblock
    mov rdi, r13
    call bcache_get                 ; re-fetch: printing child stats uses cache
    test rax, rax
    jz .done
    lea r14, [rax + rbp]
    movzx r15d, word [r14 + 4]
    cmp r15d, 8
    jb .nextblock
    mov ebx, [r14]                  ; ino
    test ebx, ebx
    jz .skip
    ; copy name
    movzx edx, byte [r14 + 6]
    lea rdi, [rsp + 256]
    lea rsi, [r14 + 8]
    push rdx
    call memcpy
    pop rdx
    mov byte [rsp + 256 + rdx], 0
    mov edi, ebx
    lea rsi, [rsp + INODE_BUF]
    call ext2_read_inode
    movzx eax, word [rsp + INODE_BUF + I_MODE]
    mov ecx, eax
    and ecx, S_IFMT
    mov edx, 'd'
    cmp ecx, S_IFDIR
    je .t
    mov edx, '-'
.t:
    and eax, 0o777
    mov ecx, [rsp + INODE_BUF + I_SIZE]
    movzx r8d, word [rsp + INODE_BUF + I_LINKS]
    lea r9, [rsp + 256]
    KLOG `%c%03o %3u %8u  `, rdx, rax, r8, rcx
    KLOG `%s\n`, r9
.skip:
    add rbp, r15
    jmp .entry
.nextblock:
    inc qword [rsp + 512]
    jmp .block
.done:
    xor eax, eax
    jmp .out
.notdir:
    mov rax, -E_NOTDIR
.out:
    FS_UNLOCK
    add rsp, 2 * INODE_BUF + 280
    POP_CALLEE
    ret

; vfs_getcwd(rdi = ino, rsi = buf, rdx = size): absolute path of a directory
vfs_getcwd:
    PUSH_CALLEE
    sub rsp, INODE_BUF + 264
    ; [rsp] inode buf, [rsp+128] name (256)
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jnz .have
    mov ebx, EXT2_ROOT_INO
.have:
    cmp byte [fs_mounted], 0
    je .root
    cmp ebx, EXT2_ROOT_INO
    je .root
    FS_LOCK
    ; build backwards at the end of the output buffer
    lea r14, [r12 + r13 - 1]
    mov byte [r14], 0
.up:
    cmp ebx, EXT2_ROOT_INO
    je .built
    ; parent = lookup(cur, "..")
    mov edi, ebx
    mov rsi, rsp
    call ext2_read_inode
    mov rdi, rsp
    LSTR rsi, ".."
    mov edx, 2
    call dir_lookup
    test rax, rax
    jz .built
    mov r15, rax
    mov edi, r15d
    mov rsi, rsp
    call ext2_read_inode
    mov rdi, rsp
    mov esi, ebx
    lea rdx, [rsp + INODE_BUF]
    call dir_name_of
    test rax, rax
    jz .built
    lea rdi, [rsp + INODE_BUF]
    call strlen
    lea rcx, [rax + 1]
    mov rdx, r14
    sub rdx, r12
    cmp rcx, rdx
    jae .built                      ; out of room
    sub r14, rax
    mov rdi, r14
    lea rsi, [rsp + INODE_BUF]
    mov rdx, rax
    call memcpy
    dec r14
    mov byte [r14], '/'
    mov rbx, r15
    jmp .up
.built:
    FS_UNLOCK
    ; move to start of buffer
    mov rdi, r12
    mov rsi, r14
    mov rdi, r14
    call strlen
    lea rdx, [rax + 1]
    mov rdi, r12
    mov rsi, r14
    call memmove
    cmp byte [r12], 0
    jne .out
.root:
    mov word [r12], '/'
.out:
    add rsp, INODE_BUF + 264
    POP_CALLEE
    ret

; fs_sync_all: flush the device write cache
fs_sync_all:
    cmp byte [fs_mounted], 0
    je .out
    jmp blk_flush
.out:
    ret

; fs_strerror(rax = -errno) -> rax = message
fs_strerror:
    neg rax
    lea rcx, [errtab]
.l:
    cmp qword [rcx], 0
    je .unk
    cmp [rcx], rax
    je .found
    add rcx, 16
    jmp .l
.found:
    mov rax, [rcx + 8]
    ret
.unk:
    lea rax, [err_unknown]
    ret

section .rodata
align 8
errtab:
    dq E_NOENT, err_noent, E_IO, err_io, E_NOMEM, err_nomem
    dq E_EXIST, err_exist, E_NOTDIR, err_notdir, E_ISDIR, err_isdir
    dq E_INVAL, err_inval, E_NOSPC, err_nospc, E_NAMETOOLONG, err_toolong
    dq E_NOTEMPTY, err_notempty, E_TIMEDOUT, err_timedout
    dq E_CONNREFUSED, err_refused, E_CONNRESET, err_reset
    dq E_HOSTUNREACH, err_unreach, 0, 0
err_noent:      db "no such file or directory", 0
err_io:         db "I/O error", 0
err_nomem:      db "out of memory", 0
err_exist:      db "already exists", 0
err_notdir:     db "not a directory", 0
err_isdir:      db "is a directory", 0
err_inval:      db "invalid argument", 0
err_nospc:      db "no space left on device", 0
err_toolong:    db "name too long", 0
err_notempty:   db "directory not empty", 0
err_timedout:   db "timed out", 0
err_refused:    db "connection refused", 0
err_reset:      db "connection reset", 0
err_unreach:    db "host unreachable", 0
err_unknown:    db "error", 0

section .bss
alignb 8
fs_mutex:       resb mutex_size
boot_unix_time: resq 1

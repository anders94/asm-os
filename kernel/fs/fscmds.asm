; =============================================================================
; fscmds.asm - filesystem shell commands
; =============================================================================
section .text

; shell_cwd -> rax = cwd inode of the current thread (root if unset)
shell_cwd:
    mov rax, [gs:percpu.current]
    mov rax, [rax + thread.cwd]
    test rax, rax
    jnz .out
    mov eax, EXT2_ROOT_INO
.out:
    ret

; fs_report(rax = result, rsi = path): print error if rax < 0
fs_report:
    test rax, rax
    jns .ok
    push rsi
    call fs_strerror
    pop rsi
    mov rdx, rax
    LSTR rdi, `%s: %s\n`
    jmp kprintf
.ok:
    ret

%macro NEED_FS 0
    cmp byte [fs_mounted], 0
    jne %%ok
    LSTR rdi, `no filesystem mounted\n`
    jmp kputs
%%ok:
%endmacro

CMD "ls", cmd_ls, "list directory: ls [path]"
cmd_ls:
    NEED_FS
    push rbx
    LSTR rbx, "."
    cmp rdi, 2
    jb .go
    mov rbx, [rsi + 8]
.go:
    call shell_cwd
    mov rdi, rbx
    mov rsi, rax
    call fs_list
    mov rsi, rbx
    call fs_report
    pop rbx
    ret

CMD "cd", cmd_cd, "change directory: cd [path]"
cmd_cd:
    NEED_FS
    push rbx
    push r12
    sub rsp, INODE_BUF + 8
    LSTR rbx, "/"
    cmp rdi, 2
    jb .go
    mov rbx, [rsi + 8]
.go:
    call shell_cwd
    mov rdi, rbx
    mov rsi, rax
    call fs_lookup
    test rax, rax
    js .err
    mov r12, rax
    mov edi, eax
    mov rsi, rsp
    call fs_stat
    movzx eax, word [rsp + I_MODE]
    and eax, S_IFMT
    cmp eax, S_IFDIR
    jne .notdir
    mov rax, [gs:percpu.current]
    mov [rax + thread.cwd], r12
    jmp .out
.notdir:
    mov rax, -E_NOTDIR
.err:
    mov rsi, rbx
    call fs_report
.out:
    add rsp, INODE_BUF + 8
    pop r12
    pop rbx
    ret

CMD "pwd", cmd_pwd, "print working directory"
cmd_pwd:
    call shell_cwd
    mov rdi, rax
    lea rsi, [shell_cwd_path]
    mov edx, 256
    call vfs_getcwd
    LSTR rdi, `%s\n`
    lea rsi, [shell_cwd_path]
    jmp kprintf

CMD "cat", cmd_cat, "print file: cat <path>"
cmd_cat:
    NEED_FS
    PUSH_CALLEE
    cmp rdi, 2
    jb .usage
    mov rbx, [rsi + 8]
    call shell_cwd
    mov rdi, rbx
    mov rsi, rax
    call fs_lookup
    test rax, rax
    js .err
    mov r12, rax                    ; ino
    mov edi, 4096
    call kmalloc
    mov r13, rax
    xor r14d, r14d                  ; offset
    xor r15d, r15d                  ; last char
.loop:
    mov edi, r12d
    mov rsi, r14
    mov rdx, r13
    mov ecx, 4095
    call fs_read
    test rax, rax
    js .err_free
    jz .eof
    add r14, rax
    mov byte [r13 + rax], 0
    movzx r15d, byte [r13 + rax - 1]
    LSTR rdi, "%s"
    mov rsi, r13
    call kprintf
    jmp .loop
.eof:
    cmp r15d, 10
    je .free
    test r14, r14
    jz .free
    mov edi, 10
    call kputc
.free:
    mov rdi, r13
    call kfree
    POP_CALLEE
    ret
.err_free:
    push rax
    mov rdi, r13
    call kfree
    pop rax
.err:
    mov rsi, rbx
    call fs_report
    POP_CALLEE
    ret
.usage:
    LSTR rdi, `usage: cat <path>\n`
    call kputs
    POP_CALLEE
    ret

; join argv[2..] with spaces into shell_buf -> rax = length
join_args:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi                    ; argc
    mov r13, rsi                    ; argv
    xor r14d, r14d                  ; length
    mov ebx, 2
.l:
    cmp rbx, r12
    jae .done
    cmp ebx, 2
    je .noSpace
    mov byte [shell_buf + r14], ' '
    inc r14
.noSpace:
    mov rdi, [r13 + rbx*8]
    call strlen
    lea rcx, [r14 + rax]
    cmp rcx, SHELL_LINE
    jae .done
    lea rdi, [shell_buf + r14]
    mov rsi, [r13 + rbx*8]
    mov rdx, rax
    add r14, rax
    call memcpy
    inc rbx
    jmp .l
.done:
    mov rax, r14
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; write/append: argv[1] = path, rest = text
write_common:
    NEED_FS
    push rbx
    push r12
    push r13
    mov r13d, edx                   ; append flag
    cmp rdi, 2
    jb .usage
    mov rbx, [rsi + 8]
    call join_args
    mov r12, rax
    call shell_cwd
    mov rdi, rbx
    mov rsi, rax
    lea rdx, [shell_buf]
    mov rcx, r12
    mov r8d, r13d
    call fs_write_file
    mov rsi, rbx
    call fs_report
    pop r13
    pop r12
    pop rbx
    ret
.usage:
    LSTR rdi, `usage: write|append <path> <text...>\n`
    call kputs
    pop r13
    pop r12
    pop rbx
    ret

CMD "write", cmd_write, "write text to file: write <path> <text...>"
cmd_write:
    xor edx, edx
    jmp write_common

CMD "append", cmd_append, "append text to file: append <path> <text...>"
cmd_append:
    mov edx, 1
    jmp write_common

CMD "mkdir", cmd_mkdir, "create directory: mkdir <path>"
cmd_mkdir:
    NEED_FS
    cmp rdi, 2
    jb .usage
    push rbx
    mov rbx, [rsi + 8]
    call shell_cwd
    mov rdi, rbx
    mov rsi, rax
    call fs_mkdir
    mov rsi, rbx
    call fs_report
    pop rbx
    ret
.usage:
    LSTR rdi, `usage: mkdir <path>\n`
    jmp kputs

CMD "rm", cmd_rm, "remove file: rm <path>"
cmd_rm:
    xor edx, edx
    jmp rm_common
CMD "rmdir", cmd_rmdir, "remove empty directory: rmdir <path>"
cmd_rmdir:
    mov edx, 1
rm_common:
    NEED_FS
    cmp rdi, 2
    jb .usage
    push rbx
    push r12
    sub rsp, 8
    mov r12d, edx
    mov rbx, [rsi + 8]
    call shell_cwd
    mov rdi, rbx
    mov rsi, rax
    mov edx, r12d
    call fs_remove
    mov rsi, rbx
    call fs_report
    add rsp, 8
    pop r12
    pop rbx
    ret
.usage:
    LSTR rdi, `usage: rm|rmdir <path>\n`
    jmp kputs

CMD "stat", cmd_stat, "show inode: stat <path>"
cmd_stat:
    NEED_FS
    cmp rdi, 2
    jb .usage
    push rbx
    push r12
    sub rsp, INODE_BUF + 8
    mov rbx, [rsi + 8]
    call shell_cwd
    mov rdi, rbx
    mov rsi, rax
    call fs_lookup
    test rax, rax
    js .err
    mov r12, rax
    mov edi, eax
    mov rsi, rsp
    call fs_stat
    movzx eax, word [rsp + I_MODE]
    mov ecx, [rsp + I_SIZE]
    movzx edx, word [rsp + I_LINKS]
    mov r8d, [rsp + I_BLOCKS]
    KLOG `inode %u  mode %o  size %u  links %u  `, r12, rax, rcx, rdx
    mov eax, [rsp + I_MTIME]
    KLOG `sectors %u  mtime %u\n`, r8, rax
    jmp .out
.err:
    mov rsi, rbx
    call fs_report
.out:
    add rsp, INODE_BUF + 8
    pop r12
    pop rbx
    ret
.usage:
    LSTR rdi, `usage: stat <path>\n`
    jmp kputs

CMD "mkfile", cmd_mkfile, "create test file: mkfile <path> <bytes>"
cmd_mkfile:
    NEED_FS
    PUSH_CALLEE
    cmp rdi, 3
    jb .usage
    mov rbx, [rsi + 8]
    mov rdi, [rsi + 16]
    call parse_uint
    jc .usage
    mov r12, rax                    ; bytes left
    mov edi, 4096
    call kmalloc
    mov r13, rax
    ; pattern: line-structured text so it is easy to verify
    xor ecx, ecx
.fill:
    mov eax, ecx
    and eax, 63
    cmp eax, 63
    je .nl
    mov eax, ecx
    shr eax, 6
    xor edx, edx
    push rcx
    mov ecx, 26
    div ecx
    pop rcx
    add edx, 'a'
    mov [r13 + rcx], dl
    jmp .fnext
.nl:
    mov byte [r13 + rcx], 10
.fnext:
    inc ecx
    cmp ecx, 4096
    jb .fill
    ; truncate/create, then append chunks
    call shell_cwd
    mov r15, rax
    mov rdi, rbx
    mov rsi, r15
    mov rdx, r13
    xor ecx, ecx
    xor r8d, r8d
    call fs_write_file
    test rax, rax
    js .err
.chunk:
    test r12, r12
    jz .done
    mov r14, r12
    cmp r14, 4096
    jbe .c
    mov r14d, 4096
.c:
    mov rdi, rbx
    mov rsi, r15
    mov rdx, r13
    mov rcx, r14
    mov r8d, 1
    call fs_write_file
    test rax, rax
    js .err
    sub r12, r14
    jmp .chunk
.done:
    mov rdi, r13
    call kfree
    POP_CALLEE
    ret
.err:
    mov rsi, rbx
    call fs_report
    mov rdi, r13
    call kfree
    POP_CALLEE
    ret
.usage:
    LSTR rdi, `usage: mkfile <path> <bytes>\n`
    call kputs
    POP_CALLEE
    ret

CMD "df", cmd_df, "filesystem usage"
cmd_df:
    NEED_FS
    mov rcx, [fs_sb]
    mov eax, [rcx + SB_BLOCKS]
    mov edx, [rcx + SB_FREE_BLOCKS]
    mov r8d, [rcx + SB_INODES]
    mov r9d, [rcx + SB_FREE_INODES]
    KLOG `ext2: %u blocks of %u bytes, %u free; %u inodes, `, rax, [fs_bs], rdx, r8
    KLOG `%u free; disk I/O %u reads %u writes\n`, r9, [blk_reads], [blk_writes]
    ret

CMD "sync", cmd_sync, "flush disk cache"
cmd_sync:
    jmp fs_sync_all

section .bss
shell_buf:      resb SHELL_LINE + 8

; =============================================================================
; kernel.inc - global constants, structures and macros for the asm-os kernel
;
; ABI (all kernel code): System V-like.
;   args:      rdi, rsi, rdx, rcx, r8, r9  (then stack)
;   return:    rax (rdx for a second value); CF=1 signals error where noted
;   preserved: rbx, rbp, r12-r15, rsp
;   clobbered: rax, rcx, rdx, rsi, rdi, r8-r11, flags
; Functions that deviate document it in their header comment.
; =============================================================================
%ifndef KERNEL_INC
%define KERNEL_INC

%include "bootinfo.inc"

PAGE_SIZE           equ 4096
HEAP_BASE           equ 0xFFFFC00000000000
MAX_CPUS            equ 64

; page table flags
PTE_P               equ 1 << 0
PTE_W               equ 1 << 1
PTE_U               equ 1 << 2
PTE_PWT             equ 1 << 3
PTE_PCD             equ 1 << 4
PTE_PS              equ 1 << 7
PTE_G               equ 1 << 8
PTE_ADDR_MASK       equ 0x000FFFFFFFFFF000

; GDT selectors (per-CPU GDT, see gdt.asm)
SEL_KCODE           equ 0x08
SEL_KDATA           equ 0x10
SEL_TSS             equ 0x18

; Interrupt vectors
VEC_SERIAL          equ 0x24
VEC_MSI_BASE        equ 0x40        ; 0x40..0x6F allocated to MSI-X
VEC_IPI_RESCHED     equ 0xF0
VEC_IPI_HALT        equ 0xF1
VEC_TIMER           equ 0xF8
VEC_SPURIOUS        equ 0xFF

; errno-ish codes (returned negated in rax where documented).
; Functions returning "pointer or -errno" must be checked with
;   cmp rax, -4096 / ja error   (kernel pointers are negative as signed!)
E_OK                equ 0
E_NOENT             equ 2
E_IO                equ 5
E_NOMEM             equ 12
E_EXIST             equ 17
E_NOTDIR            equ 20
E_ISDIR             equ 21
E_INVAL             equ 22
E_NOSPC             equ 28
E_NAMETOOLONG       equ 36
E_NOTEMPTY          equ 39
E_TIMEDOUT          equ 110
E_CONNREFUSED       equ 111
E_CONNRESET         equ 104

; -----------------------------------------------------------------------------
; per-CPU data, reached through GS base ([gs:percpu.field])
; -----------------------------------------------------------------------------
struc percpu
    .self           resq 1      ; linear address of this struct
    .id             resq 1      ; logical CPU index (0 = BSP)
    .apic_id        resq 1
    .current        resq 1      ; running thread
    .idle           resq 1      ; this CPU's idle thread
    .ticks          resq 1      ; timer interrupts on this CPU
    .slice          resq 1      ; ticks left in current time slice
    .irq_nest       resq 1
    .switches       resq 1
    .gdtr           resb 16     ; 10-byte pseudo-descriptor (padded)
    .gdt            resq 8      ; null, kcode, kdata, tss(lo,hi)
    .tss            resb 112    ; 104-byte TSS (padded)
    .online         resq 1
endstruc
PERCPU_SIZE         equ 512     ; stride in percpu_area (>= percpu_size)

; interrupt frame built by isr_common (offsets from frame pointer)
IF_R15  equ 0
IF_R14  equ 8
IF_R13  equ 16
IF_R12  equ 24
IF_R11  equ 32
IF_R10  equ 40
IF_R9   equ 48
IF_R8   equ 56
IF_RBP  equ 64
IF_RDI  equ 72
IF_RSI  equ 80
IF_RDX  equ 88
IF_RCX  equ 96
IF_RBX  equ 104
IF_RAX  equ 112
IF_VEC  equ 120
IF_ERR  equ 128
IF_RIP  equ 136
IF_CS   equ 144
IF_RFL  equ 152
IF_RSP  equ 160
IF_SS   equ 168

; -----------------------------------------------------------------------------
; threads
; -----------------------------------------------------------------------------
T_RUNNING           equ 1
T_RUNNABLE          equ 2
T_BLOCKED           equ 3
T_DEAD              equ 4

WAKE_SIGNAL         equ 1
WAKE_TIMEOUT        equ 2

struc thread
    .rsp            resq 1      ; saved stack pointer (must be first)
    .state          resq 1
    .next           resq 1      ; runqueue / waitqueue link
    .on_cpu         resq 1      ; 1 while some CPU is executing on its stack
    .id             resq 1
    .name           resb 16
    .stack_base     resq 1
    .stack_size     resq 1
    .waitq          resq 1      ; waitqueue we are blocked on (or 0)
    .deadline       resq 1      ; wake-up tick (0 = none)
    .sleep_next     resq 1      ; link in sleepers list
    .all_next       resq 1      ; link in list of all threads
    .cpu            resq 1      ; CPU it last ran on
    .wake_reason    resq 1
    .entry          resq 1
    .arg            resq 1
    .runs           resq 1      ; times scheduled
    .cwd            resq 1      ; cwd inode number (shell)
endstruc

; wait queue: FIFO of blocked threads (protected by sched_lock)
struc waitq
    .head           resq 1
    .tail           resq 1
endstruc

; sleeping mutex
struc mutex
    .owner          resq 1
    .wq             resq 2
endstruc

; -----------------------------------------------------------------------------
; macros
; -----------------------------------------------------------------------------

; Convert physical address in register to direct-map virtual (in place)
%macro P2V 1
    %ifidni %1, rax
        push rcx
        mov rcx, DIRECT_MAP
        add rax, rcx
        pop rcx
    %else
        push rax
        mov rax, DIRECT_MAP
        add %1, rax
        pop rax
    %endif
%endmacro

; Convert direct-map virtual to physical (in place)
%macro V2P 1
    %ifidni %1, rax
        push rcx
        mov rcx, DIRECT_MAP
        sub rax, rcx
        pop rcx
    %else
        push rax
        mov rax, DIRECT_MAP
        sub %1, rax
        pop rax
    %endif
%endmacro

; printf-style logging:  KLOG "fmt %d", arg1, arg2 ...  (up to 5 args)
; Preserves ALL registers (including caller-saved).
%macro KLOG 1-6
    [section .rodata]
    %%s: db %1, 0
    __?SECT?__
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    %if %0 >= 6
        push %6
    %endif
    %if %0 >= 5
        push %5
    %endif
    %if %0 >= 4
        push %4
    %endif
    %if %0 >= 3
        push %3
    %endif
    %if %0 >= 2
        push %2
    %endif
    %if %0 >= 6
        pop rsi
        pop rdx
        pop rcx
        pop r8
        pop r9
    %elif %0 >= 5
        pop rsi
        pop rdx
        pop rcx
        pop r8
    %elif %0 >= 4
        pop rsi
        pop rdx
        pop rcx
    %elif %0 >= 3
        pop rsi
        pop rdx
    %elif %0 >= 2
        pop rsi
    %endif
    lea rdi, [rel %%s]
    call kprintf
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
%endmacro

; PANIC "message"  - never returns
%macro PANIC 1
    [section .rodata]
    %%s: db %1, 0
    __?SECT?__
    lea rdi, [rel %%s]
    jmp panic
%endmacro

; Define a zero-terminated string in .rodata and load its address
%macro LSTR 2
    [section .rodata]
    %%s: db %2, 0
    __?SECT?__
    lea %1, [rel %%s]
%endmacro

%macro PUSH_CALLEE 0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
%endmacro

%macro POP_CALLEE 0
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
%endmacro

; byte swap helpers for network order
%macro HTONS 1
    xchg %1h, %1l
%endmacro

%endif

; =============================================================================
; sched.asm - preemptive kernel threads on all CPUs
;
; One global run queue and one global lock (sched_lock) protect all thread
; state, wait queues, the sleeper list and mutexes. sched_lock is always taken
; with interrupts disabled. A context switch happens with sched_lock held; the
; thread we switch *to* releases it (xv6 style), so a thread that is switching
; out can never be picked up by another CPU before its registers are saved.
; =============================================================================
THREAD_STACK        equ 32768
SLICE_TICKS         equ 2

section .text

; switch_context(rdi = prev, rsi = next) -> rax = prev (in the resumed thread:
; the thread that switched to us)
switch_context:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    pushfq
    mov [rdi + thread.rsp], rsp
    mov rsp, [rsi + thread.rsp]
    mov rax, rdi
    popfq
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rq_enqueue(rdi = thread)   [sched_lock held]
rq_enqueue:
    mov qword [rdi + thread.next], 0
    mov rax, [rq_tail]
    test rax, rax
    jz .empty
    mov [rax + thread.next], rdi
    mov [rq_tail], rdi
    ret
.empty:
    mov [rq_head], rdi
    mov [rq_tail], rdi
    ret

; rq_dequeue() -> rax = thread or 0   [sched_lock held]
rq_dequeue:
    mov rax, [rq_head]
    test rax, rax
    jz .out
    mov rcx, [rax + thread.next]
    mov [rq_head], rcx
    test rcx, rcx
    jnz .out
    mov qword [rq_tail], 0
.out:
    ret

; sched_kick: wake one idle CPU (other than us) with an IPI  [sched_lock held]
sched_kick:
    mov rax, [idle_mask]
    mov rcx, [gs:percpu.id]
    btr rax, rcx
    test rax, rax
    jz .out
    bsf rcx, rax
    imul rcx, rcx, PERCPU_SIZE
    lea rcx, [percpu_area + rcx]
    mov edi, [rcx + percpu.apic_id]
    mov esi, VEC_IPI_RESCHED
    call lapic_send_ipi
.out:
    ret

; make_runnable(rdi = thread)  [sched_lock held]
make_runnable:
    mov qword [rdi + thread.state], T_RUNNABLE
    call rq_enqueue
    jmp sched_kick

; schedule: switch to the next runnable thread.  [sched_lock held, IF=0]
; If the current thread is still T_RUNNING it goes back on the run queue.
schedule:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, [gs:percpu.current]
    mov r12, [gs:percpu.idle]
    cmp rbx, r12
    je .pick
    cmp qword [rbx + thread.state], T_RUNNING
    jne .pick
    mov qword [rbx + thread.state], T_RUNNABLE
    mov rdi, rbx
    call rq_enqueue
.pick:
    call rq_dequeue
    test rax, rax
    jnz .have
    mov rax, r12
.have:
    mov qword [rax + thread.state], T_RUNNING
    mov qword [gs:percpu.slice], SLICE_TICKS
    ; maintain idle mask
    mov rcx, [gs:percpu.id]
    cmp rax, r12
    jne .busy
    lock bts [idle_mask], rcx
    jmp .mask_done
.busy:
    lock btr [idle_mask], rcx
.mask_done:
    cmp rax, rbx
    je .same
    mov qword [rax + thread.on_cpu], 1
    mov [rax + thread.cpu], rcx
    inc qword [rax + thread.runs]
    inc qword [gs:percpu.switches]
    mov [gs:percpu.current], rax
    mov rdi, rbx
    mov rsi, rax
    call switch_context
    mov rdi, rax
    call sched_post_switch
.same:
    add rsp, 8
    pop r12
    pop rbx
    ret

; sched_post_switch(rdi = thread we switched away from)  [sched_lock held]
sched_post_switch:
    mov qword [rdi + thread.on_cpu], 0
    cmp qword [rdi + thread.state], T_DEAD
    jne .out
    jmp thread_reap
.out:
    ret

; thread_reap(rdi = dead thread)  [sched_lock held]: unlink and free
thread_reap:
    push rbx
    mov rbx, rdi
    lea rax, [all_threads]
.find:
    mov rcx, [rax]
    test rcx, rcx
    jz .unlinked
    cmp rcx, rbx
    je .unlink
    lea rax, [rcx + thread.all_next]
    jmp .find
.unlink:
    mov rcx, [rbx + thread.all_next]
    mov [rax], rcx
.unlinked:
    dec qword [thread_count]
    mov rdi, [rbx + thread.stack_base]
    call kfree
    mov rdi, rbx
    call kfree
    pop rbx
    ret

; thread_start: first code run by a new thread (rax = previous thread)
thread_start:
    mov rdi, rax
    call sched_post_switch
    lea rdi, [sched_lock]
    call spin_unlock
    sti
    mov rax, [gs:percpu.current]
    mov rdi, [rax + thread.arg]
    call [rax + thread.entry]
    jmp thread_exit

; thread_create(rdi = entry, rsi = arg, rdx = name) -> rax = thread (0 on OOM)
; The thread starts runnable.
thread_create:
    PUSH_CALLEE
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov edi, thread_size
    call kzalloc
    test rax, rax
    jz .fail
    mov rbx, rax
    mov edi, THREAD_STACK
    call kmalloc
    test rax, rax
    jz .fail_free
    mov [rbx + thread.stack_base], rax
    mov qword [rbx + thread.stack_size], THREAD_STACK
    mov [rbx + thread.entry], r12
    mov [rbx + thread.arg], r13
    lea rdi, [rbx + thread.name]
    mov rsi, r14
    mov edx, 16
    call strncpy0
    mov eax, 1
    lock xadd [next_tid], rax
    mov [rbx + thread.id], rax
    ; inherit cwd
    cmp byte [sched_running], 0
    je .nocwd
    mov rax, [gs:percpu.current]
    mov rax, [rax + thread.cwd]
    mov [rbx + thread.cwd], rax
.nocwd:
    ; initial frame for switch_context: rflags, r15..rbx, return address
    mov rax, [rbx + thread.stack_base]
    add rax, THREAD_STACK
    sub rax, 8 * 8
    mov qword [rax + 0], 0x2        ; rflags (IF=0)
    mov qword [rax + 8], 0
    mov qword [rax + 16], 0
    mov qword [rax + 24], 0
    mov qword [rax + 32], 0
    mov qword [rax + 40], 0
    mov qword [rax + 48], 0
    lea rcx, [thread_start]
    mov [rax + 56], rcx
    mov [rbx + thread.rsp], rax

    lea rdi, [sched_lock]
    call spin_lock_irqsave
    mov r15, rax
    mov rax, [all_threads]
    mov [rbx + thread.all_next], rax
    mov [all_threads], rbx
    inc qword [thread_count]
    mov rdi, rbx
    call make_runnable
    lea rdi, [sched_lock]
    mov rsi, r15
    call spin_unlock_irqrestore
    mov rax, rbx
    POP_CALLEE
    ret
.fail_free:
    mov rdi, rbx
    call kfree
.fail:
    xor eax, eax
    POP_CALLEE
    ret

; thread_exit: terminate the calling thread. Never returns.
thread_exit:
    cli
    lea rdi, [sched_lock]
    call spin_lock
    mov rax, [gs:percpu.current]
    mov qword [rax + thread.state], T_DEAD
    call schedule
    PANIC "dead thread rescheduled"

; thread_yield
thread_yield:
    pushfq
    cli
    lea rdi, [sched_lock]
    call spin_lock
    call schedule
    lea rdi, [sched_lock]
    call spin_unlock
    popfq
    ret

; sched_init_cpu: turn the running boot context into this CPU's idle thread
sched_init_cpu:
    push rbx
    mov edi, thread_size
    call kzalloc
    test rax, rax
    jz .oom
    mov rbx, rax
    mov qword [rbx + thread.state], T_RUNNING
    mov qword [rbx + thread.on_cpu], 1
    mov rax, [gs:percpu.id]
    mov [rbx + thread.cpu], rax
    lea rdi, [rbx + thread.name]
    LSTR rsi, "idle"
    mov edx, 16
    call strncpy0
    ; idle threads get id 0, not on all_threads list
    mov [gs:percpu.idle], rbx
    mov [gs:percpu.current], rbx
    mov rcx, [gs:percpu.id]
    lock bts [idle_mask], rcx
    pop rbx
    ret
.oom:
    PANIC "sched: out of memory"

; idle_loop: run by every CPU once initialised. Scheduling happens on the
; interrupt exit path (timer or reschedule IPI).
idle_loop:
    sti
    hlt
    jmp idle_loop

; sched_irq_exit: preemption point at the end of interrupt dispatch (IF=0)
sched_irq_exit:
    cmp byte [sched_running], 0
    je .out
    cmp qword [gs:percpu.irq_nest], 0
    jne .out
    cmp qword [rq_head], 0
    je .out
    mov rax, [gs:percpu.current]
    cmp rax, [gs:percpu.idle]
    je .resched
    cmp qword [gs:percpu.slice], 0
    jne .out
.resched:
    lea rdi, [sched_lock]
    call spin_lock
    mov rax, [gs:percpu.current]
    cmp qword [rax + thread.state], T_RUNNING
    jne .unlock
    call schedule
.unlock:
    lea rdi, [sched_lock]
    call spin_unlock
.out:
    ret

; -----------------------------------------------------------------------------
; wait queues, sleeping, timeouts
; -----------------------------------------------------------------------------

; wq_append(rdi = wq, rsi = thread)  [sched_lock held]
wq_append:
    mov qword [rsi + thread.next], 0
    mov [rsi + thread.waitq], rdi
    mov rax, [rdi + waitq.tail]
    test rax, rax
    jz .empty
    mov [rax + thread.next], rsi
    mov [rdi + waitq.tail], rsi
    ret
.empty:
    mov [rdi + waitq.head], rsi
    mov [rdi + waitq.tail], rsi
    ret

; wq_remove(rdi = wq, rsi = thread)  [sched_lock held]
wq_remove:
    xor ecx, ecx                    ; prev
    mov rax, [rdi + waitq.head]
.find:
    test rax, rax
    jz .out
    cmp rax, rsi
    je .found
    mov rcx, rax
    mov rax, [rax + thread.next]
    jmp .find
.found:
    mov rdx, [rsi + thread.next]
    test rcx, rcx
    jz .head
    mov [rcx + thread.next], rdx
    jmp .tail
.head:
    mov [rdi + waitq.head], rdx
.tail:
    cmp [rdi + waitq.tail], rsi
    jne .out
    mov [rdi + waitq.tail], rcx
.out:
    mov qword [rsi + thread.waitq], 0
    ret

; sleepers_remove(rdi = thread)  [sched_lock held]
sleepers_remove:
    lea rax, [sleepers]
.find:
    mov rcx, [rax]
    test rcx, rcx
    jz .out
    cmp rcx, rdi
    je .unlink
    lea rax, [rcx + thread.sleep_next]
    jmp .find
.unlink:
    mov rcx, [rdi + thread.sleep_next]
    mov [rax], rcx
.out:
    mov qword [rdi + thread.deadline], 0
    ret

; wake_thread(rdi = thread, rsi = reason)  [sched_lock held]
wake_thread:
    cmp qword [rdi + thread.state], T_BLOCKED
    jne .out
    push rbx
    mov rbx, rdi
    mov [rbx + thread.wake_reason], rsi
    mov rdi, [rbx + thread.waitq]
    test rdi, rdi
    jz .nowq
    mov rsi, rbx
    call wq_remove
.nowq:
    cmp qword [rbx + thread.deadline], 0
    je .nosleep
    mov rdi, rbx
    call sleepers_remove
.nosleep:
    cmp qword [rbx + thread.on_cpu], 0
    je .enqueue
    ; still on its CPU (hasn't switched out yet): just let it continue
    mov qword [rbx + thread.state], T_RUNNING
    pop rbx
    ret
.enqueue:
    mov rdi, rbx
    call make_runnable
    pop rbx
.out:
    ret

; block_current(rdi = wq or 0, rsi = deadline tick or 0)  [sched_lock held]
block_current:
    push rbx
    mov rbx, [gs:percpu.current]
    mov qword [rbx + thread.state], T_BLOCKED
    mov qword [rbx + thread.wake_reason], 0
    mov qword [rbx + thread.waitq], 0
    mov [rbx + thread.deadline], rsi
    test rsi, rsi
    jz .nodl
    mov rax, [sleepers]
    mov [rbx + thread.sleep_next], rax
    mov [sleepers], rbx
.nodl:
    test rdi, rdi
    jz .out
    mov rsi, rbx
    call wq_append
.out:
    pop rbx
    ret

; waitq_prepare(rdi = wq)  [caller has IF=0]
; Mark the current thread blocked on wq. Follow with a condition re-check and
; then schedule_wait (or waitq_cancel if the condition became true).
waitq_prepare:
    xor esi, esi
; waitq_prepare_timeout(rdi = wq, rsi = deadline tick)  [IF=0]
waitq_prepare_timeout:
    push rdi
    push rsi
    lea rdi, [sched_lock]
    call spin_lock
    pop rsi
    pop rdi
    call block_current
    lea rdi, [sched_lock]
    jmp spin_unlock

; schedule_wait() -> rax = wake reason  [IF=0]
schedule_wait:
    lea rdi, [sched_lock]
    call spin_lock
    mov rax, [gs:percpu.current]
    cmp qword [rax + thread.state], T_BLOCKED
    jne .woken
    call schedule
.woken:
    mov rax, [gs:percpu.current]
    mov rax, [rax + thread.wake_reason]
    push rax
    lea rdi, [sched_lock]
    call spin_unlock
    pop rax
    ret

; waitq_cancel(rdi = wq)  [IF=0]: undo waitq_prepare
waitq_cancel:
    lea rdi, [sched_lock]
    call spin_lock
    mov rdi, [gs:percpu.current]
    cmp qword [rdi + thread.state], T_BLOCKED
    jne .out
    mov esi, WAKE_SIGNAL
    call wake_thread
.out:
    lea rdi, [sched_lock]
    jmp spin_unlock

; waitq_wake_all(rdi = wq)
waitq_wake_all:
    push rbx
    push r12
    mov rbx, rdi
    lea rdi, [sched_lock]
    call spin_lock_irqsave
    mov r12, rax
.loop:
    mov rdi, [rbx + waitq.head]
    test rdi, rdi
    jz .done
    mov esi, WAKE_SIGNAL
    call wake_thread
    jmp .loop
.done:
    lea rdi, [sched_lock]
    mov rsi, r12
    call spin_unlock_irqrestore
    pop r12
    pop rbx
    ret

; waitq_wake_one(rdi = wq)
waitq_wake_one:
    push rbx
    push r12
    mov rbx, rdi
    lea rdi, [sched_lock]
    call spin_lock_irqsave
    mov r12, rax
    mov rdi, [rbx + waitq.head]
    test rdi, rdi
    jz .done
    mov esi, WAKE_SIGNAL
    call wake_thread
.done:
    lea rdi, [sched_lock]
    mov rsi, r12
    call spin_unlock_irqrestore
    pop r12
    pop rbx
    ret

; ms_to_deadline(rdi = ms) -> rax = absolute tick (at least next tick + 1)
ms_to_deadline:
    lea rax, [rdi + MS_PER_TICK - 1]
    xor edx, edx
    mov ecx, MS_PER_TICK
    div rcx
    add rax, [ticks]
    inc rax
    ret

; thread_sleep_ms(rdi = ms)
thread_sleep_ms:
    push rbx
    call ms_to_deadline
    mov rbx, rax
    pushfq
    cli
    lea rdi, [sched_lock]
    call spin_lock
    xor edi, edi
    mov rsi, rbx
    call block_current
    call schedule
    lea rdi, [sched_lock]
    call spin_unlock
    popfq
    pop rbx
    ret

; sched_timer_tick: wake sleepers whose deadline passed (BSP timer IRQ)
sched_timer_tick:
    cmp byte [sched_running], 0
    je .out
    cmp qword [sleepers], 0
    je .out
    lea rdi, [sched_lock]
    call spin_lock
.scan:
    mov rdi, [sleepers]
    mov rdx, [ticks]
.l:
    test rdi, rdi
    jz .done
    cmp [rdi + thread.deadline], rdx
    jbe .expire
    mov rdi, [rdi + thread.sleep_next]
    jmp .l
.expire:
    mov esi, WAKE_TIMEOUT
    call wake_thread
    jmp .scan
.done:
    lea rdi, [sched_lock]
    call spin_unlock
.out:
    ret

; -----------------------------------------------------------------------------
; mutexes (may sleep; never take one with IF=0 or from IRQ context)
; -----------------------------------------------------------------------------

; mutex_lock(rdi = mutex)
mutex_lock:
    push rbx
    mov rbx, rdi
    pushfq
    cli
    lea rdi, [sched_lock]
    call spin_lock
.retry:
    cmp qword [rbx + mutex.owner], 0
    jne .wait
    mov rax, [gs:percpu.current]
    mov [rbx + mutex.owner], rax
    lea rdi, [sched_lock]
    call spin_unlock
    popfq
    pop rbx
    ret
.wait:
    lea rdi, [rbx + mutex.wq]
    xor esi, esi
    call block_current
    call schedule
    jmp .retry

; mutex_unlock(rdi = mutex)
mutex_unlock:
    push rbx
    mov rbx, rdi
    pushfq
    cli
    lea rdi, [sched_lock]
    call spin_lock
    mov qword [rbx + mutex.owner], 0
    mov rdi, [rbx + mutex.wq + waitq.head]
    test rdi, rdi
    jz .none
    mov esi, WAKE_SIGNAL
    call wake_thread
.none:
    lea rdi, [sched_lock]
    call spin_unlock
    popfq
    pop rbx
    ret

section .data
align 8
sched_lock:     dq 0
next_tid:       dq 1
sched_running:  db 0

section .bss
alignb 8
rq_head:        resq 1
rq_tail:        resq 1
sleepers:       resq 1
all_threads:    resq 1
thread_count:   resq 1
idle_mask:      resq 1

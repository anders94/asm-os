; =============================================================================
; spinlock.asm - test-and-test-and-set spinlocks (a lock is one qword)
; All functions preserve every register except rax.
; =============================================================================
section .text

; spin_lock(rdi = lock)
spin_lock:
    lock bts qword [rdi], 0
    jnc .got
.spin:
    pause
    test qword [rdi], 1
    jnz .spin
    lock bts qword [rdi], 0
    jc .spin
.got:
    ret

; spin_unlock(rdi = lock)
spin_unlock:
    mov qword [rdi], 0
    ret

; spin_trylock(rdi = lock) -> CF=0 acquired, CF=1 busy
spin_trylock:
    lock bts qword [rdi], 0
    ret

; spin_lock_irqsave(rdi = lock) -> rax = saved rflags; interrupts disabled
spin_lock_irqsave:
    pushfq
    cli
    call spin_lock
    pop rax
    ret

; spin_unlock_irqrestore(rdi = lock, rsi = saved rflags)
spin_unlock_irqrestore:
    mov qword [rdi], 0
    test esi, 0x200
    jz .noint
    sti
.noint:
    ret

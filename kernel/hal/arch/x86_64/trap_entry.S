/* Long-mode exception and SYSCALL entry. GS selects the local CPU only
 * in the kernel. The NMI rendezvous never depends on the GS swap window.
 * All C calls use the System V ABI with a 16-byte aligned caller stack. */
.section .text.exceptions, "ax", @progbits
.global pcLoadTables
.type pcLoadTables, @function
pcLoadTables:
    lgdt (%rdi)
    pushq $0x08
    lea 1f(%rip), %rax
    push %rax
    lretq
1:
    mov $0x10, %eax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %ss
    mov $0x28, %eax
    ltr %ax
    lidt (%rsi)
    ret
.size pcLoadTables, . - pcLoadTables

/* Each IDT gate targets one fixed-width stub. Supply an error code only
 * for exceptions and hardware interrupts where the CPU omitted one. */
.macro vector number
    .balign 16
    .if \number == 2
        jmp pcTlbRendezvous
    .else
        .if (\number != 8) && (\number < 10 || \number > 14) && (\number != 17) && (\number != 21) && (\number != 29) && (\number != 30)
            pushq $0
        .endif
        pushq $\number
        jmp pcInterrupt
    .endif
.endm

.balign 16
.global pcVectors
.type pcVectors, @function
pcVectors:
    .altmacro
    .set index, 0
    .rept 256
        vector %index
        .set index, index + 1
    .endr
    .noaltmacro
    .balign 16
.size pcVectors, . - pcVectors

/* NMI uses a private IST slot even when a VM owner has interrupts masked.
 * No stack switch, scheduler callback or lock is safe at this boundary.
 * CPUID leaf 1 gives the physical xAPIC ID for the acknowledgement bitmap. */
pcTlbRendezvous:
    push %rax
    push %rbx
    push %rcx
    push %rdx
    mov %cr3, %rax
    mov %rax, %cr3
    mov $1, %eax
    cpuid
    shr $24, %ebx
    lock btrq %rbx, pcTlbPending(%rip)
    pop %rdx
    pop %rcx
    pop %rbx
    pop %rax
    iretq

/* SYSCALL does not switch stacks. Construct the same five-word frame
 * as a ring transition, with a synthetic vector outside the IDT. */
.global pcSyscall
.type pcSyscall, @function
pcSyscall:
    swapgs
    mov %rsp, %gs:16
    mov %gs:8, %rsp
    pushq $0x1b
    pushq %gs:16
    push %r11
    pushq $0x23
    push %rcx
    pushq $0
    pushq $256
    jmp pcSave
.size pcSyscall, . - pcSyscall

pcInterrupt:
    testb $3, 24(%rsp)
    jz pcSave
    swapgs
pcSave:
    cld
    clac
    push %rax
    push %rbx
    push %rcx
    push %rdx
    push %rbp
    push %rsi
    push %rdi
    push %r8
    push %r9
    push %r10
    push %r11
    push %r12
    push %r13
    push %r14
    push %r15
    sub $528, %rsp
    mov %cr2, %rax
    mov %rax, 520(%rsp)
    testb $3, 672(%rsp)
    jz pcDispatch
    /* FXSAVE leaves reserved bytes untouched. Signal frames expose the
     * whole image to userspace, so clear those bytes before saving it. */
    mov %rsp, %rdi
    xor %eax, %eax
    mov $64, %ecx
    rep stosq
    fxsave64 (%rsp)
    mov $0xc0000100, %ecx
    rdmsr
    shl $32, %rdx
    or %rdx, %rax
    mov %rax, 512(%rsp)
    xor %ebp, %ebp
pcDispatch:
    mov %rsp, %rdi
    call pcTrapDispatch
pcRestore:
    testb $3, 672(%rsp)
    jz pcRestoreGpr
    /* The thread may have migrated. Publish the clean top of this
     * thread's stack in both the SYSCALL and ring-transition slots. */
    lea 704(%rsp), %rax
    mov %rax, %gs:8
    mov %rax, %gs:36
    mov 512(%rsp), %rax
    mov %rax, %rdx
    shr $32, %rdx
    mov $0xc0000100, %ecx
    wrmsr
    /* The supported TLS ABI uses FS only. Do not inherit an outgoing
     * thread's user GS base after a migration or context switch. */
    xor %eax, %eax
    xor %edx, %edx
    mov $0xc0000102, %ecx
    wrmsr
    fxrstor64 (%rsp)
    swapgs
pcRestoreGpr:
    add $528, %rsp
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %r11
    pop %r10
    pop %r9
    pop %r8
    pop %rdi
    pop %rsi
    pop %rbp
    pop %rdx
    pop %rcx
    pop %rbx
    pop %rax
    add $16, %rsp
    iretq

.global pcReturnToUser
.type pcReturnToUser, @function
pcReturnToUser:
    lea -704(%rsi), %rsp
    mov %rdi, %rsi
    mov %rsp, %rdi
    mov $88, %ecx
    rep movsq
    jmp pcRestore
.size pcReturnToUser, . - pcReturnToUser

.global pcRunIrq
.type pcRunIrq, @function
pcRunIrq:
    push %rbp
    mov %rsp, %rbp
    mov %rdi, %rsp
    mov %rsi, %rdi
    call pcDispatchIrq
    mov %rbp, %rsp
    pop %rbp
    ret
.size pcRunIrq, . - pcRunIrq

/* System V callee-saved state. The incoming thread owns the queue lock. */
.section .text.context, "ax", @progbits
.global pcSwitchContext
.type pcSwitchContext, @function
pcSwitchContext:
    push %rbp
    push %rbx
    push %r12
    push %r13
    push %r14
    push %r15
    mov %rsp, (%rdi)
    mov %rsi, %rsp
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %rbx
    pop %rbp
    ret
.size pcSwitchContext, . - pcSwitchContext

.global pcThreadTrampoline
.type pcThreadTrampoline, @function
pcThreadTrampoline:
    mov %r12, %rdi
    mov %r13, %rsi
    call kernelThreadBootstrap
    ud2
.size pcThreadTrampoline, . - pcThreadTrampoline

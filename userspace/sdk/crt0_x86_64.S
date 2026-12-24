/* Linux initial stack, followed by System V ABI calls into the SDK. */
.section .text._start, "ax", @progbits
.global _start
.type _start, @function
_start:
    cld
    mov %rsp, %rdi
    xor %ebp, %ebp
    call _cater_user_entry
    ud2
.size _start, . - _start

/* SYSCALL consumes RCX and R11. Its fourth argument lives in R10. */
.section .text._cater_syscall, "ax", @progbits
.global _cater_syscall
.type _cater_syscall, @function
_cater_syscall:
    mov 8(%rsp), %rax
    mov %rcx, %r10
    syscall
    ret
.size _cater_syscall, . - _cater_syscall

/* Keep the entry point and context on the child's stack. Linux x86-64
 * places child_tid before the optional TLS pointer. */
.section .text._cater_clone, "ax", @progbits
.global _cater_clone
.type _cater_clone, @function
_cater_clone:
    sub $16, %rsi
    mov %rcx, (%rsi)
    mov %r8, 8(%rsi)
    mov %rdx, %r10
    xor %r8d, %r8d
    mov $56, %eax
    syscall
    test %rax, %rax
    jnz 1f
    pop %rax
    pop %rdi
    xor %ebp, %ebp
    call *%rax
    xor %edi, %edi
    mov $60, %eax
    syscall
    ud2
1:
    ret
.size _cater_clone, . - _cater_clone

/* AArch64 ELF entry. The initial stack holds argc, argv, envp and auxv. */
.section .text._start, "ax", %progbits
.global _start
.type _start, %function
_start:
    mov x0, sp
    mov x29, xzr
    mov x30, xzr
    bl _cater_user_entry
    brk #0
.size _start, . - _start

.section .text._cater_syscall, "ax", %progbits
.global _cater_syscall
.type _cater_syscall, %function
_cater_syscall:
    mov x8, x6
    svc #0
    ret
.size _cater_syscall, . - _cater_syscall

/* clone resumes on the new stack in the child. Keep the entry pair there
 * so neither the parent frame nor a caller-saved register is needed. */
.section .text._cater_clone, "ax", %progbits
.global _cater_clone
.type _cater_clone, %function
_cater_clone:
    stp x3, x4, [x1, #-16]!
    mov x4, x2
    mov x3, xzr
    mov x8, #220
    svc #0
    cbnz x0, 1f
    ldp x9, x0, [sp], #16
    mov x29, xzr
    blr x9
    mov x0, xzr
    mov x8, #93
    svc #0
    brk #0
1:
    ret
.size _cater_clone, . - _cater_clone

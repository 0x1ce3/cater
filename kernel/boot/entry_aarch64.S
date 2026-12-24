/* Limine hands off at EL1. Keep its stack and use SP_EL1 on exceptions. */
.section .text._start, "ax", %progbits
.global _start
.type _start, %function
_start:
    msr daifset, #15
    mov x9, sp
    msr spsel, #1
    mov sp, x9
    msr tpidr_el1, xzr
    mov x29, xzr
    mov x30, xzr
    b limineBootEntry
.size _start, . - _start

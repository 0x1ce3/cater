/* AAPCS64 integer-only kernel. FP/SIMD belong to the EL0 exception frame. */
.section .text.context, "ax", %progbits
.global armSwitchContext
.type armSwitchContext, %function
armSwitchContext:
    stp x19, x20, [sp, #-96]!
    stp x21, x22, [sp, #16]
    stp x23, x24, [sp, #32]
    stp x25, x26, [sp, #48]
    stp x27, x28, [sp, #64]
    stp x29, x30, [sp, #80]
    mov x9, sp
    str x9, [x0]
    mov sp, x1
    ldp x21, x22, [sp, #16]
    ldp x23, x24, [sp, #32]
    ldp x25, x26, [sp, #48]
    ldp x27, x28, [sp, #64]
    ldp x29, x30, [sp, #80]
    ldp x19, x20, [sp], #96
    ret
.size armSwitchContext, . - armSwitchContext

.global armThreadTrampoline
.type armThreadTrampoline, %function
armThreadTrampoline:
    mov x0, x19
    mov x1, x20
    mov x30, xzr
    b kernelThreadBootstrap
.size armThreadTrampoline, . - armThreadTrampoline

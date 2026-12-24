/* AArch64 exception vectors and EL0 register return.
 * Kernel code is built with general-purpose registers only. Save FP/SIMD
 * exactly once at the EL0 boundary before migration or interrupt nesting. */
.arch armv8-a+simd
.section .text.exceptions, "ax", %progbits
.macro vector target
    .balign 128
    b \target
.endm

.balign 2048
.global armVectors
.type armVectors, %function
armVectors:
    .rept 2
    vector sync_entry
    vector irq_entry
    vector fatal_entry
    vector fatal_entry
    .endr
    vector sync_entry
    vector irq_entry
    vector fatal_entry
    vector fatal_entry
    .rept 4
    vector fatal_entry
    .endr
.balign 2048
.size armVectors, . - armVectors

sync_entry:
    stp x0, x1, [sp, #-16]!
    mov x1, #0
    b save
irq_entry:
    stp x0, x1, [sp, #-16]!
    mov x1, #1
    b save
fatal_entry:
    stp x0, x1, [sp, #-16]!
    mov x1, #2
save:
    sub sp, sp, #832
    stp x2, x3, [sp, #16]
    add x2, sp, #832
    ldp x2, x3, [x2]
    stp x2, x3, [sp]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    stp x16, x17, [sp, #128]
    stp x18, x19, [sp, #144]
    stp x20, x21, [sp, #160]
    stp x22, x23, [sp, #176]
    stp x24, x25, [sp, #192]
    stp x26, x27, [sp, #208]
    stp x28, x29, [sp, #224]
    mrs x2, sp_el0
    stp x30, x2, [sp, #240]
    mrs x2, elr_el1
    mrs x3, spsr_el1
    stp x2, x3, [sp, #256]
    mrs x4, esr_el1
    mrs x5, far_el1
    stp x4, x5, [sp, #272]
    tst x3, #15
    b.ne dispatch
    mrs x2, tpidr_el0
    mrs x3, fpcr
    mrs x4, fpsr
    stp x2, x3, [sp, #288]
    stp x4, xzr, [sp, #304]
    stp q0, q1, [sp, #320]
    stp q2, q3, [sp, #352]
    stp q4, q5, [sp, #384]
    stp q6, q7, [sp, #416]
    stp q8, q9, [sp, #448]
    stp q10, q11, [sp, #480]
    stp q12, q13, [sp, #512]
    stp q14, q15, [sp, #544]
    stp q16, q17, [sp, #576]
    stp q18, q19, [sp, #608]
    stp q20, q21, [sp, #640]
    stp q22, q23, [sp, #672]
    stp q24, q25, [sp, #704]
    stp q26, q27, [sp, #736]
    stp q28, q29, [sp, #768]
    stp q30, q31, [sp, #800]
    mov x29, xzr
dispatch:
    mov x0, sp
    bl armTrapDispatch
restore:
    ldp x2, x3, [sp, #256]
    msr elr_el1, x2
    msr spsr_el1, x3
    tst x3, #15
    b.ne restore_gpr
    ldp x2, x3, [sp, #288]
    ldr x4, [sp, #304]
    msr tpidr_el0, x2
    msr fpcr, x3
    msr fpsr, x4
    ldr x2, [sp, #248]
    msr sp_el0, x2
    ldp q0, q1, [sp, #320]
    ldp q2, q3, [sp, #352]
    ldp q4, q5, [sp, #384]
    ldp q6, q7, [sp, #416]
    ldp q8, q9, [sp, #448]
    ldp q10, q11, [sp, #480]
    ldp q12, q13, [sp, #512]
    ldp q14, q15, [sp, #544]
    ldp q16, q17, [sp, #576]
    ldp q18, q19, [sp, #608]
    ldp q20, q21, [sp, #640]
    ldp q22, q23, [sp, #672]
    ldp q24, q25, [sp, #704]
    ldp q26, q27, [sp, #736]
    ldp q28, q29, [sp, #768]
    ldp q30, q31, [sp, #800]
restore_gpr:
    ldr x30, [sp, #240]
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldp x18, x19, [sp, #144]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldp x28, x29, [sp, #224]
    add sp, sp, #848
    eret

/* The extra 16 bytes mirror the vector scratch pair above the frame. */
.global armReturnToUser
.type armReturnToUser, %function
armReturnToUser:
    sub x1, x1, #848
    mov sp, x1
    mov x2, #52
1:
    ldp x3, x4, [x0], #16
    stp x3, x4, [x1], #16
    subs x2, x2, #1
    b.ne 1b
    b restore
.size armReturnToUser, . - armReturnToUser

/* Only hard IRQ work runs on the shared per-CPU stack. */
.global armRunIrq
.type armRunIrq, %function
armRunIrq:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov sp, x0
    bl armDispatchIrq
    mov sp, x29
    ldp x29, x30, [sp], #16
    ret
.size armRunIrq, . - armRunIrq

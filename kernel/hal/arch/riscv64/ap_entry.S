/* The boot adapter passes a pointer to the HAL launch block in a0.
 * Load every field before installing the new kernel mappings. */
.section .text.smp, "ax", @progbits
.global riscvApEntry
.type riscvApEntry, @function
.balign 4
riscvApEntry:
    ld t1,  0(a0)   /* satp_value */
    ld t2,  8(a0)   /* stack_top */
    ld t3, 16(a0)   /* per_cpu_ptr */
    ld a0, 24(a0)   /* boot_ctx -> first argument to riscvSecondaryMain */

    /* Switch to Cater's W^X kernel root page table and flush TLBs. */
    csrw satp, t1
    sfence.vma zero, zero

    /* Establish dedicated kernel stack, Per-CPU tp, and clean unwind sentinels. */
    mv sp, t2
    mv tp, t3
    mv s0, zero
    mv ra, zero
    csrw sscratch, zero

    tail riscvSecondaryMain
.size riscvApEntry, . - riscvApEntry

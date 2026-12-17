/* RISC-V 64 secondary hart (AP) bootstrap entry invoked by Limine MP handoff.
 *
 * Limine calls `riscvApEntry(a0 = *LimineMpInfo)`.
 * Offset 32 of `LimineMpInfo` holds `extra_argument`, which points to our
 * `ApLaunchBlock` containing:
 *   offset 0:  satp_value (u64)
 *   offset 8:  stack_top (usize)
 *   offset 16: per_cpu_ptr (usize)
 *   offset 24: boot_ctx (*const SecondaryBootContext)
 *
 * Switches immediately to Cater's W^X kernel page table, loads the AP's own
 * guard-paged stack and `tp` Per-CPU pointer, clears frame/return sentinels,
 * and tail-jumps into `riscvSecondaryMain`.
 */

.section .text.smp, "ax", @progbits
.global riscvApEntry
.type riscvApEntry, @function
.balign 4
riscvApEntry:
    /* Load *ApLaunchBlock from LimineMpInfo.extra_argument (offset 32). */
    ld t0, 32(a0)

    ld t1,  0(t0)   /* satp_value */
    ld t2,  8(t0)   /* stack_top */
    ld t3, 16(t0)   /* per_cpu_ptr */
    ld a0, 24(t0)   /* boot_ctx -> first argument to riscvSecondaryMain */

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

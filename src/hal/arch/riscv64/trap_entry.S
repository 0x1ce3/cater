/* RISC-V 64 Supervisor-mode Trap Vector (`stvec`, Direct mode).
 *
 * Contract:
 *   - While executing in S-mode, `sscratch == 0`.
 *   - While executing in U-mode, `sscratch == trap_stack_top` (`raw_stack_top - 16`),
 *     where `0(trap_stack_top)` (`560(sp)` after pushing `TrapFrame`) holds the
 *     current hart's kernel `PerCpu` pointer (`tp`).
 *
 * Saves all 31 GPRs plus `sstatus`, `sepc`, `stval`, and `scause` into a
 * 16-byte-aligned `TrapFrame` (70 * 8 = 560 bytes), reloads kernel `tp` when
 * trapping from U-mode, invokes `riscvTrapDispatch(*TrapFrame) -> *TrapFrame`,
 * restores from the returned frame pointer, and executes `sret`.
 */

.section .text.trap, "ax", @progbits
.global riscvTrapVector
.type riscvTrapVector, @function
.balign 4
riscvTrapVector:
    /* Swap sp and sscratch to detect U-mode vs S-mode origin. */
    csrrw sp, sscratch, sp
    bnez sp, .Lsave_frame

    /* Trapped from S-mode: restore original kernel sp and keep sscratch == 0. */
    csrrw sp, sscratch, sp

.Lsave_frame:
    /* Allocate 560-byte (16-byte aligned) TrapFrame on the kernel stack. */
    addi sp, sp, -560

    sd x1,    8(sp)
    /* x2 (sp) is saved after reading original sp below. */
    sd x3,   24(sp)
    sd x4,   32(sp)
    sd x5,   40(sp)
    sd x6,   48(sp)
    sd x7,   56(sp)
    sd x8,   64(sp)
    sd x9,   72(sp)
    sd x10,  80(sp)
    sd x11,  88(sp)
    sd x12,  96(sp)
    sd x13, 104(sp)
    sd x14, 112(sp)
    sd x15, 120(sp)
    sd x16, 128(sp)
    sd x17, 136(sp)
    sd x18, 144(sp)
    sd x19, 152(sp)
    sd x20, 160(sp)
    sd x21, 168(sp)
    sd x22, 176(sp)
    sd x23, 184(sp)
    sd x24, 192(sp)
    sd x25, 200(sp)
    sd x26, 208(sp)
    sd x27, 216(sp)
    sd x28, 224(sp)
    sd x29, 232(sp)
    sd x30, 240(sp)
    sd x31, 248(sp)

    /* Record zero slot and interrupted sp (sscratch if from U-mode, sp+560 if from S-mode). */
    sd zero, 0(sp)
    csrr t0, sstatus
    sd t0, 256(sp)
    csrr t1, sepc
    sd t1, 264(sp)
    csrr t2, stval
    sd t2, 272(sp)
    csrr t3, scause
    sd t3, 280(sp)

    /* Determine original sp based on sstatus.SPP (bit 8). */
    andi t4, t0, (1 << 8)
    bnez t4, .Lfrom_smode_sp
    csrr t5, sscratch
    sd t5, 16(sp)
    /* Clear sscratch while running inside S-mode and reload current hart's kernel PerCpu tp. */
    csrw sscratch, zero
    ld tp, 560(sp)

    /* User code may use the hard-float Linux ABI. Save before allowing nested
     * interrupts or migration, then forbid FP in the integer-only kernel. */
    .option push
    .option arch, +d
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    fsd f\n, (288+8*\n)(sp)
    .endr
    frcsr t4
    sd t4, 544(sp)
    sd zero, 552(sp)
    li t4, (3 << 13)
    csrc sstatus, t4
    .option pop
    j .Lcall_dispatch

.Lfrom_smode_sp:
    addi t5, sp, 560
    sd t5, 16(sp)

.Lcall_dispatch:
    /* Call Zig handler: a0 = *TrapFrame, returns a0 = *TrapFrame to restore. */
    mv a0, sp
    call riscvTrapDispatch
    mv sp, a0

.Lrestore_from_sp:
    /* Mask local S-mode interrupts before touching sscratch/CSRs; sret restores SIE <- SPIE. */
    csrci sstatus, 2

    /* Restore CSRs from TrapFrame with SIE cleared so no IRQ fires before sret. */
    ld t0, 256(sp)
    ld t1, 264(sp)
    andi t2, t0, -3
    csrw sstatus, t2
    csrw sepc, t1

    /* If returning to U-mode (SPP == 0), save live kernel tp at 560(sp) and park sp+560 in sscratch. */
    andi t4, t0, (1 << 8)
    bnez t4, .Lrestore_gprs
    /* FS is enabled by the saved user sstatus. Restore even a clean image:
     * another thread may have run on this hart since the original trap. */
    .option push
    .option arch, +d
    ld t4, 544(sp)
    fscsr t4
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    fld f\n, (288+8*\n)(sp)
    .endr
    .option pop
    sd tp, 560(sp)
    addi t5, sp, 560
    csrw sscratch, t5

.Lrestore_gprs:
    ld x1,    8(sp)
    ld x3,   24(sp)
    /* Note: restore x4 (tp) only when returning to U-mode; in S-mode keep live kernel tp. */
    andi t4, t0, (1 << 8)
    bnez t4, .Lskip_tp_restore
    ld x4,   32(sp)
.Lskip_tp_restore:
    ld x5,   40(sp)
    ld x6,   48(sp)
    ld x7,   56(sp)
    ld x8,   64(sp)
    ld x9,   72(sp)
    ld x10,  80(sp)
    ld x11,  88(sp)
    ld x12,  96(sp)
    ld x13, 104(sp)
    ld x14, 112(sp)
    ld x15, 120(sp)
    ld x16, 128(sp)
    ld x17, 136(sp)
    ld x18, 144(sp)
    ld x19, 152(sp)
    ld x20, 160(sp)
    ld x21, 168(sp)
    ld x22, 176(sp)
    ld x23, 184(sp)
    ld x24, 192(sp)
    ld x25, 200(sp)
    ld x26, 208(sp)
    ld x27, 216(sp)
    ld x28, 224(sp)
    ld x29, 232(sp)
    ld x30, 240(sp)
    ld x31, 248(sp)

    /* Restore interrupted stack pointer last (works identically for S-mode and U-mode). */
    ld x2,   16(sp)
    sret
.size riscvTrapVector, . - riscvTrapVector

/* Hard IRQs run with SIE clear. Leave the frame and return link on the
 * interrupted stack so trap-exit preemption can suspend that thread safely.
 * The C ABI preserves s0 across the call, even with frame pointers off. */
.global riscvRunIrq
.type riscvRunIrq, @function
.balign 4
riscvRunIrq:
    addi sp, sp, -16
    sd ra, 8(sp)
    sd s0, 0(sp)
    addi s0, sp, 16
    mv sp, a0
    mv a0, a1
    call riscvDispatchIrq
    addi sp, s0, -16
    ld s0, 0(sp)
    ld ra, 8(sp)
    addi sp, sp, 16
    ret
.size riscvRunIrq, . - riscvRunIrq

/* void riscvReturnToUser(const TrapFrame *src_frame [a0], usize trap_stack_top [a1])
 *
 * Copies `src_frame` (560 bytes) from heap storage to `trap_stack_top - 560`,
 * resets `sp` to that TrapFrame, and enters U-mode via `.Lrestore_from_sp`.
 */
.global riscvReturnToUser
.type riscvReturnToUser, @function
.balign 4
riscvReturnToUser:
    csrci sstatus, 2
    addi t6, a1, -560
    mv t5, t6
    mv t4, a0
    li t3, 70
.Lcopy_user_frame:
    ld t2, 0(t4)
    sd t2, 0(t5)
    addi t4, t4, 8
    addi t5, t5, 8
    addi t3, t3, -1
    bnez t3, .Lcopy_user_frame
    mv sp, t6
    j .Lrestore_from_sp
.size riscvReturnToUser, . - riscvReturnToUser

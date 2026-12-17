/* RISC-V 64 Supervisor-mode Trap Vector (`stvec`, Direct mode).
 *
 * Contract:
 *   - While executing in S-mode, `sscratch == 0`.
 *   - While executing in U-mode (Phase 2+), `sscratch == kernel_stack_top`.
 *
 * Saves all 31 GPRs plus `sstatus`, `sepc`, `stval`, and `scause` into a
 * 16-byte-aligned `TrapFrame` (36 * 8 = 288 bytes), invokes
 * `riscvTrapDispatch(*TrapFrame) -> *TrapFrame`, restores from the returned
 * frame pointer, and executes `sret`.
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
    /* Allocate 288-byte (16-byte aligned) TrapFrame on the kernel stack. */
    addi sp, sp, -288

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

    /* Record zero slot and interrupted sp (sscratch if from U-mode, sp+288 if from S-mode). */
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
    /* Clear sscratch while running inside S-mode trap handler. */
    csrw sscratch, zero
    j .Lcall_dispatch

.Lfrom_smode_sp:
    addi t5, sp, 288
    sd t5, 16(sp)

.Lcall_dispatch:
    /* Call Zig handler: a0 = *TrapFrame, returns a0 = *TrapFrame to restore. */
    mv a0, sp
    call riscvTrapDispatch
    mv sp, a0

    /* Restore CSRs from TrapFrame. */
    ld t0, 256(sp)
    ld t1, 264(sp)
    csrw sstatus, t0
    csrw sepc, t1

    /* If returning to U-mode (SPP == 0), park kernel stack top in sscratch. */
    andi t4, t0, (1 << 8)
    bnez t4, .Lrestore_gprs
    addi t5, sp, 288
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

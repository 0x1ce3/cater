/* RISC-V 64 callee-saved kernel thread context switch and thread entry trampoline.
 *
 * `riscvSwitchContext(prev_sp_out: *usize, next_sp: usize)`:
 *   Saves callee-saved registers (`ra`, `s0`-`s11`) onto the outgoing thread's
 *   kernel stack (112 bytes, 16-byte aligned), stores the resulting stack pointer
 *   into `*prev_sp_out`, switches `sp` to `next_sp`, restores the incoming
 *   thread's callee-saved registers, and returns into the incoming thread.
 *
 * `riscvThreadTrampoline`:
 *   Initial `ra` for newly spawned kernel threads. Reads the thread entry
 *   function from `s1` and argument from `s2`, passes them in `a0`/`a1` to
 *   `kernelThreadBootstrap`, and guarantees `s0 == 0` for clean panic unwinding.
 */

.section .text.context, "ax", @progbits
.global riscvSwitchContext
.type riscvSwitchContext, @function
.balign 4
riscvSwitchContext:
    addi sp, sp, -112
    sd ra,   0(sp)
    sd s0,   8(sp)
    sd s1,  16(sp)
    sd s2,  24(sp)
    sd s3,  32(sp)
    sd s4,  40(sp)
    sd s5,  48(sp)
    sd s6,  56(sp)
    sd s7,  64(sp)
    sd s8,  72(sp)
    sd s9,  80(sp)
    sd s10, 88(sp)
    sd s11, 96(sp)

    sd sp, 0(a0)
    mv sp, a1

    ld ra,   0(sp)
    ld s0,   8(sp)
    ld s1,  16(sp)
    ld s2,  24(sp)
    ld s3,  32(sp)
    ld s4,  40(sp)
    ld s5,  48(sp)
    ld s6,  56(sp)
    ld s7,  64(sp)
    ld s8,  72(sp)
    ld s9,  80(sp)
    ld s10, 88(sp)
    ld s11, 96(sp)
    addi sp, sp, 112
    ret
.size riscvSwitchContext, . - riscvSwitchContext

.global riscvThreadTrampoline
.type riscvThreadTrampoline, @function
.balign 4
riscvThreadTrampoline:
    mv a0, s1
    mv a1, s2
    mv s0, zero
    mv ra, zero
    tail kernelThreadBootstrap
.size riscvThreadTrampoline, . - riscvThreadTrampoline

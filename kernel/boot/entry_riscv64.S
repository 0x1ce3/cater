/* RISC-V 64 kernel entry trampoline for Limine.
 *
 * Clears the frame pointer (s0/fp) and return address (ra) so the kernel
 * panic stack unwinder always hits a clean sentinel (fp == 0) at the root
 * frame, and zeros tp until Per-CPU storage is initialized.
 */

.section .text._start, "ax", @progbits
.global _start
.type _start, @function
.balign 4
_start:
    /* Establish clean unwinding sentinels before entering Zig code. */
    mv s0, zero
    mv ra, zero
    mv tp, zero
    csrw sscratch, zero

    /* Tail-jump into the Limine protocol translator. */
    tail limineBootEntry
.size _start, . - _start

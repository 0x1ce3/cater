/* Cater RISC-V 64 U-Mode Startup Trampoline (`_start`).
 *
 * Receives the Linux RISC-V ELF psABI initial user stack pointer (`sp`):
 *   0(sp)         = argc
 *   8(sp)         = argv[0] ... NULL
 *   (argv_end+8)  = envp[0] ... NULL
 *   (envp_end+8)  = auxv pairs ... AT_NULL
 *
 * Passes raw `sp` in `a0` to Zig `_cater_user_entry` with a 16-byte-aligned stack
 * and zeroed frame pointer (`s0`) / return address (`ra`).
 */

.section .text._start, "ax", @progbits
.global _start
.type _start, @function
.balign 4
_start:
    .option push
    .option norelax
    mv a0, sp
    andi sp, sp, -16
    li s0, 0
    li ra, 0
    call _cater_user_entry
    unimp
    .option pop
.size _start, . - _start

/* Linux clone returns in the child with a new sp. Stash the entry
 * function and its argument on that stack before entering the kernel.
 * The parent never switches stacks or writes the child result. */
.section .text._cater_clone, "ax", @progbits
.global _cater_clone
.type _cater_clone, @function
.balign 4
_cater_clone:
    addi a1, a1, -16
    sd a3, 0(a1)
    sd a4, 8(a1)
    mv a4, a2
    li a3, 0
    li a7, 220
    ecall
    bnez a0, 1f
    ld t0, 0(sp)
    ld a0, 8(sp)
    addi sp, sp, 16
    li s0, 0
    jalr t0
    li a0, 0
    li a7, 93
    ecall
    unimp
1:
    ret
.size _cater_clone, . - _cater_clone

/* The C ABI already places the first six arguments in a0..a5. */
.section .text._cater_syscall, "ax", @progbits
.global _cater_syscall
.type _cater_syscall, @function
_cater_syscall:
    mv a7, a6
    ecall
    ret
.size _cater_syscall, . - _cater_syscall

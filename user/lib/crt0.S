/* Cater OS RISC-V 64 U-Mode Startup Trampoline (`_start`).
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

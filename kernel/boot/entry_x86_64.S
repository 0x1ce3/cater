/* Limine supplies the initial stack in long mode. Establish a clean
 * System V call boundary before entering the protocol adapter. */
.section .text._start, "ax", @progbits
.global _start
.type _start, @function
_start:
    cli
    cld
    xor %ebp, %ebp
    and $-16, %rsp
    call limineBootEntry
    ud2
.size _start, . - _start

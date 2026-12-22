/* The boot adapter supplies the launch context. Switch roots only once
 * both the kernel mapping and the guarded idle stack are available. */
.section .text.smp, "ax", @progbits
.global pcStartCpu
.type pcStartCpu, @function
pcStartCpu:
    cli
    cld
    mov %rdx, %cr3
    mov %rsi, %rsp
    xor %ebp, %ebp
    call pcSecondaryMain
    ud2
.size pcStartCpu, . - pcStartCpu

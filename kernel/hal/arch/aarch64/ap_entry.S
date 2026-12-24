/* Move to the guarded idle stack after the boot adapter releases this CPU
 * and the HAL installs the kernel mappings. No boot protocol fields here. */
.section .text.smp, "ax", %progbits
.global armStartCpu
.type armStartCpu, %function
armStartCpu:
    msr spsel, #1
    mov sp, x1
    mov x29, xzr
    mov x30, xzr
    b armSecondaryMain
.size armStartCpu, . - armStartCpu

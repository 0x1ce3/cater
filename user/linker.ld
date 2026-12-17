/* Cater OS RISC-V 64 U-Mode Executable Linker Script.
 *
 * Places `.text` (RX), `.rodata` (R), and `.data`/`.bss` (RW) into strictly
 * separate 4 KiB-aligned PT_LOAD program headers satisfying Cater's W^X ELF64
 * loader invariant.
 */

OUTPUT_ARCH(riscv)
ENTRY(_start)

PHDRS
{
    text   PT_LOAD FILEHDR PHDRS FLAGS(5); /* PF_R | PF_X */
    rodata PT_LOAD FLAGS(4);               /* PF_R */
    data   PT_LOAD FLAGS(6);               /* PF_R | PF_W */
}

SECTIONS
{
    . = 0x0000000000400000 + SIZEOF_HEADERS;

    .text : {
        KEEP(*(.text._start))
        *(.text .text.*)
    } :text

    . = ALIGN(0x1000);
    .rodata : {
        *(.rodata .rodata.* .srodata .srodata.*)
    } :rodata

    . = ALIGN(0x1000);
    .data : {
        *(.data .data.* .sdata .sdata.*)
    } :data

    .bss (NOLOAD) : ALIGN(16) {
        *(.sbss .sbss.* .bss .bss.*)
        *(COMMON)
    } :data

    /DISCARD/ : {
        *(.eh_frame*)
        *(.comment)
        *(.riscv.attributes)
    }
}

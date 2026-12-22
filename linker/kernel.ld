/* Higher-half ELF64 linker script for Cater on riscv64.
 *
 * Enforces strict 4 KiB page separation between RX (.text), RO (.rodata),
 * and RW (.data/.bss/Limine requests) segments so the kernel can remap
 * itself with W^X hardware permissions after taking ownership of page tables.
 */

OUTPUT_FORMAT(elf64-littleriscv)
OUTPUT_ARCH(riscv)
ENTRY(_start)

PHDRS
{
    text    PT_LOAD FLAGS((1 << 0) | (1 << 2)); /* Execute + Read */
    rodata  PT_LOAD FLAGS((1 << 2));            /* Read only */
    data    PT_LOAD FLAGS((1 << 1) | (1 << 2)); /* Write + Read */
}

SECTIONS
{
    . = 0xffffffff80000000;
    PROVIDE(__kernel_start = .);

    . = ALIGN(CONSTANT(MAXPAGESIZE));
    PROVIDE(__text_start = .);
    .text : {
        *(.text._start)
        *(.text .text.*)
    } :text
    . = ALIGN(CONSTANT(MAXPAGESIZE));
    PROVIDE(__text_end = .);

    PROVIDE(__rodata_start = .);
    .rodata : {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } :rodata
    . = ALIGN(CONSTANT(MAXPAGESIZE));
    PROVIDE(__rodata_end = .);

    PROVIDE(__data_start = .);
    .limine_requests : {
        KEEP(*(.limine_requests_start))
        KEEP(*(.limine_requests))
        KEEP(*(.limine_requests_end))
    } :data

    .data : {
        *(.data .data.*)
        *(.sdata .sdata.*)
    } :data
    PROVIDE(__data_end = .);

    PROVIDE(__bss_start = .);
    .bss : {
        *(.sbss .sbss.*)
        *(.bss .bss.*)
        *(COMMON)
    } :data
    . = ALIGN(CONSTANT(MAXPAGESIZE));
    PROVIDE(__bss_end = .);
    PROVIDE(__kernel_end = .);

    /DISCARD/ : {
        *(.eh_frame*)
        *(.note .note.*)
        *(.comment)
    }
}

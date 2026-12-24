/* Single-hart SBI handoff, MMU off, a0 = hart, a1 = physical DTB.
 * No stack or absolute references until Sv39 maps the linked kernel.
 * The temporary identity alias is RX and disappears at the first root switch.
 */
.section .text._start, "ax", @progbits
.option push
.option norelax
.option nopic
.globl _start
.type _start, @function
.balign 4
_start:
    csrci sstatus, 2
    csrw sie, zero
    csrw sscratch, zero
    mv s1, a0
    mv s2, a1
    la s4, _start
    la t0, __bss_start
    la s5, __bss_end
    addi t0, t0, 7
    andi t0, t0, -8
.Lzero:
    sd zero, 0(t0)
    addi t0, t0, 8
    bltu t0, s5, .Lzero

    /* Only T-Head harts with MAEE enabled accept the extended leaf flags. */
    li s3, 0
    li a7, 0x10
    li a6, 4
    ecall
    bnez a0, .Lroot
    li t0, 0x5b7
    bne a1, t0, .Lroot
    csrr t0, 0x5c0
    li t1, 0x200000
    and t0, t0, t1
    beqz t0, .Lroot
    li s3, 0x7000000000000000
.Lroot:
    /* The image and DTB must share a 1 GiB physical window below 4 GiB. */
    srli t1, s4, 30
    srli t2, s2, 30
    bne t1, t2, .Lstop
    li t2, 4
    bgeu t1, t2, .Lstop
    la s6, .Lroot_page
    slli t2, t1, 3
    add t2, t2, s6
    slli t1, t1, 28
    or t1, t1, s3
    ori t3, t1, 0x4b
    sd t3, 0(t2)
    ori t3, t1, 0xc7
    addi t2, t2, 2040
    sd t3, 8(t2)

    /* VPN[2] 510 starts at 0xffffffff80000000. Use 4 KiB leaves so
     * .text, .rodata and writable pages never need an RWX mapping. */
    la t0, .Lmiddle
    srli t1, t0, 2
    ori t1, t1, 1
    sd t1, -16(t0)
    la t1, .Lleaves
    la t2, .Lstack
.Lbranch:
    srli t3, t1, 2
    ori t3, t3, 1
    sd t3, 0(t0)
    addi t0, t0, 8
    li t3, 4096
    add t1, t1, t3
    bltu t1, t2, .Lbranch

    la t0, .Lleaves
    mv t1, s4
    la t3, __text_end
    la t4, __data_start
    li t5, 4096
.Lleaf:
    bgeu t0, t2, .Lstop
    srli t6, t1, 2
    or t6, t6, s3
    ori t6, t6, 0x43
    bgeu t1, t3, .Ldata
    ori t6, t6, 8
.Ldata:
    bltu t1, t4, .Lpublish
    ori t6, t6, 0x84
.Lpublish:
    sd t6, 0(t0)
    addi t0, t0, 8
    add t1, t1, t5
    bltu t1, s5, .Lleaf

    li t0, 0xffffffff80000000
    sub t0, t0, s4
    la t1, .Lhigh
    add t1, t1, t0
    srli t2, s6, 12
    li t3, (8 << 60)
    or t2, t2, t3
    fence rw, rw
    sfence.vma
    csrw satp, t2
    sfence.vma
    jr t1
.Lhigh:
    la sp, .Lstack_top
    mv tp, zero
    mv s0, zero
    mv ra, zero
    mv a0, s1
    mv a1, s2
    mv a2, s4
    mv a3, s3
    tail opensbiBootEntry
.Lstop:
    wfi
    j .Lstop
.size _start, . - _start
.option pop

.section .bss.sbi, "aw", @nobits
.balign 4096
.Lroot_page: .skip 4096
.Lmiddle:    .skip 4096
.Lleaves:    .skip 8 * 4096
.Lstack:     .skip 256 * 1024
.Lstack_top:

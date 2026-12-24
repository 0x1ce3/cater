//! Layer 0 GICv3 CPU interface. Only the current CPU manipulates its ICC
//! register bank. Platform discovery and MMIO ownership stay in the driver.

/// Reserved scheduler SGI. The distributor uses group 1 for normal IRQs.
pub const ipi: u32 = 1;

/// Enable system register accesses with combined priority drop and deactivation.
pub fn enable() void {
    asm volatile ("msr icc_sre_el1, %[one]\n isb\n msr icc_ctlr_el1, xzr\n msr icc_pmr_el1, %[mask]\n msr icc_bpr1_el1, xzr\n msr icc_igrpen1_el1, %[one]\n isb"
        :
        : [one] "r" (@as(u64, 1)),
          [mask] "r" (@as(u64, 255)),
        : .{ .memory = true });
}

/// Claim a group-1 interrupt. Special INTIDs never need completion.
pub fn claim() ?u32 {
    const id = asm volatile ("mrs %[v], icc_iar1_el1\n dsb sy"
        : [v] "=r" (-> u64),
        :
        : .{ .memory = true });
    if (id >= 1020 and id < 1024) return null;
    return @truncate(id);
}

/// Order device acknowledgement before deactivating a level interrupt.
pub fn complete(id: u32) void {
    asm volatile ("dsb sy\n msr icc_eoir1_el1, %[v]\n isb"
        :
        : [v] "r" (@as(u64, id)),
        : .{ .memory = true });
}

/// Target a single CPU by affinity. QEMU virt groups up to 16 CPUs per list.
pub fn sendIpi(mpidr: u64) void {
    const affinity = ((mpidr & 0xff00000000) << 16) | ((mpidr & 0xff0000) << 16) | ((mpidr & 0xff00) << 8);
    const list = @as(u64, 1) << @as(u4, @truncate(mpidr));
    const value = affinity | (@as(u64, ipi) << 24) | list;
    asm volatile ("dsb ishst\n msr icc_sgi1r_el1, %[v]\n isb"
        :
        : [v] "r" (value),
        : .{ .memory = true });
}

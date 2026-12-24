//! Typed RISC-V 64 Supervisor-mode Control and Status Register (CSR) accessors.
//!
//! Encapsulates all inline CSR assembly for `riscv64` so register bit positions
//! and memory clobbers are maintained in a single audited module.

/// Supervisor Status (`sstatus`) bit masks.
pub const Sstatus = struct {
    /// Global Supervisor Interrupt Enable (`SIE`, bit 1).
    pub const sie: usize = 1 << 1;
    /// Supervisor Previous Interrupt Enable (`SPIE`, bit 5).
    pub const spie: usize = 1 << 5;
    /// Supervisor Previous Privilege (`SPP`, bit 8: 0 = U-mode, 1 = S-mode).
    pub const spp: usize = 1 << 8;
    /// Initial user floating-point state. The trap return path loads all F/D registers.
    pub const fs_initial: usize = 1 << 13;
    /// Permit Supervisor User Memory access (`SUM`, bit 18).
    pub const sum: usize = 1 << 18;
};

/// Supervisor Interrupt Enable (`sie`) / Pending (`sip`) bit masks.
pub const Sie = struct {
    /// Supervisor Software Interrupt (IPI, bit 1).
    pub const ssie: usize = 1 << 1;
    /// Supervisor Timer Interrupt (bit 5).
    pub const stie: usize = 1 << 5;
    /// Supervisor External Interrupt (bit 9).
    pub const seie: usize = 1 << 9;
};

/// Supervisor Address Translation and Protection (`satp`) mode field values.
pub const SatpMode = struct {
    /// Disable page translation.
    pub const bare: u64 = 0;
    /// Select three-level translation with 39-bit virtual addresses.
    pub const sv39: u64 = 8;
    /// Select four-level translation with 48-bit virtual addresses.
    pub const sv48: u64 = 9;
    /// Select five-level translation with 57-bit virtual addresses.
    pub const sv57: u64 = 10;
};

/// Reads the `sstatus` CSR.
pub inline fn readSstatus() usize {
    return asm volatile ("csrr %[out], sstatus"
        : [out] "=r" (-> usize),
    );
}

/// Writes the `sstatus` CSR.
pub inline fn writeSstatus(val: usize) void {
    asm volatile ("csrw sstatus, %[val]"
        :
        : [val] "r" (val),
        : .{ .memory = true });
}

/// Sets bits specified in `mask` inside `sstatus`.
pub inline fn setSstatus(mask: usize) void {
    asm volatile ("csrs sstatus, %[mask]"
        :
        : [mask] "r" (mask),
        : .{ .memory = true });
}

/// Clears bits specified in `mask` inside `sstatus` and returns the previous value.
pub inline fn clearSstatus(mask: usize) usize {
    return asm volatile ("csrrc %[prev], sstatus, %[mask]"
        : [prev] "=r" (-> usize),
        : [mask] "r" (mask),
        : .{ .memory = true });
}

/// Reads the `sie` CSR.
pub inline fn readSie() usize {
    return asm volatile ("csrr %[out], sie"
        : [out] "=r" (-> usize),
    );
}

/// Sets bits specified in `mask` inside `sie`.
pub inline fn setSie(mask: usize) void {
    asm volatile ("csrs sie, %[mask]"
        :
        : [mask] "r" (mask),
        : .{ .memory = true });
}

/// Clears bits specified in `mask` inside `sie`.
pub inline fn clearSie(mask: usize) void {
    asm volatile ("csrc sie, %[mask]"
        :
        : [mask] "r" (mask),
        : .{ .memory = true });
}

/// Clears bits specified in `mask` inside `sip` (e.g. clearing `SSIP` software IPI).
pub inline fn clearSip(mask: usize) void {
    asm volatile ("csrc sip, %[mask]"
        :
        : [mask] "r" (mask),
        : .{ .memory = true });
}

/// Writes the Supervisor Trap Vector Base Address (`stvec`).
pub inline fn writeStvec(val: usize) void {
    asm volatile ("csrw stvec, %[val]"
        :
        : [val] "r" (val),
        : .{ .memory = true });
}

/// Writes the `sscratch` CSR (`0` while running in S-mode, kernel stack top in U-mode).
pub inline fn writeSscratch(val: usize) void {
    asm volatile ("csrw sscratch, %[val]"
        :
        : [val] "r" (val),
        : .{ .memory = true });
}

/// Reads the `satp` CSR.
pub inline fn readSatp() u64 {
    return asm volatile ("csrr %[out], satp"
        : [out] "=r" (-> u64),
    );
}

/// Writes the `satp` CSR and executes a full local `sfence.vma`.
pub inline fn writeSatpAndFlush(satp_val: u64) void {
    asm volatile (
        \\csrw satp, %[val]
        \\sfence.vma zero, zero
        :
        : [val] "r" (satp_val),
        : .{ .memory = true });
}

/// Invalidates a single virtual address entry in the local hart TLB.
pub inline fn sfenceVmaAddr(vaddr: usize) void {
    asm volatile ("sfence.vma %[va], zero"
        :
        : [va] "r" (vaddr),
        : .{ .memory = true });
}

/// Invalidates all entries in the local hart TLB.
pub inline fn sfenceVmaAll() void {
    asm volatile ("sfence.vma zero, zero" ::: .{ .memory = true });
}

/// Reads the hardware monotonic `time` CSR (driven at FDT `timebase-frequency`).
pub inline fn readTime() u64 {
    return asm volatile ("rdtime %[out]"
        : [out] "=r" (-> u64),
    );
}

/// Reads the reserved `tp` (`x4`) Per-CPU context register.
pub inline fn readTp() usize {
    return asm volatile ("mv %[out], tp"
        : [out] "=r" (-> usize),
    );
}

/// Writes the reserved `tp` (`x4`) Per-CPU context register.
pub inline fn writeTp(val: usize) void {
    asm volatile ("mv tp, %[val]"
        :
        : [val] "r" (val),
        : .{ .memory = true });
}

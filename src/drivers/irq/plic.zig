//! RISC-V Platform-Level Interrupt Controller (PLIC) driver.
//!
//! Discovered dynamically via Flattened Device Tree (`riscv,plic0` or
//! `sifive,plic-1.0.0`) and exposed behind `controller.IrqController`.
//! Targets S-mode contexts (`context = hart_id * 2 + 1` on QEMU virt).

const addr = @import("../../mm/addr.zig");
const controller = @import("controller.zig");

const priority_base: usize = 0x0000;
const enable_base: usize = 0x2000;
const enable_stride: usize = 0x80;
const context_base: usize = 0x20_0000;
const context_stride: usize = 0x1000;
const reg_threshold_off: usize = 0x0;
const reg_claim_complete_off: usize = 0x4;

/// RISC-V PLIC MMIO driver instance.
pub const Plic = struct {
    phys_base: addr.PhysAddr = addr.PhysAddr.fromInt(0),
    virt_base: usize = 0,
    mmio_size: u64 = 0,
    discovered: bool = false,
    initialized: bool = false,

    /// Records the discovered FDT physical MMIO region without accessing registers before MMU mapping.
    pub fn discover(phys_base: addr.PhysAddr, mmio_size: u64) Plic {
        return .{
            .phys_base = phys_base,
            .virt_base = 0,
            .mmio_size = mmio_size,
            .discovered = true,
            .initialized = false,
        };
    }

    /// Activates the PLIC at its mapped kernel MMIO virtual base address.
    pub fn activateMmio(self: *Plic, virt: addr.VirtAddr) void {
        self.virt_base = @intCast(virt.value);
        self.initialized = true;
    }

    /// Configures S-mode priority threshold to 0 (accept all priorities >= 1) for `hart_id`.
    pub fn initHartContext(self: *const Plic, hart_id: u32) void {
        if (!self.initialized) return;
        const ctx = sModeContext(hart_id);
        self.write32(context_base + ctx * context_stride + reg_threshold_off, 0);
    }

    /// Enables external interrupt source `irq_id` for `hart_id` with `priority`.
    pub fn enable(self: *const Plic, hart_id: u32, irq_id: u32, priority: u32) void {
        if (!self.initialized or irq_id == 0) return;
        self.write32(priority_base + @as(usize, irq_id) * 4, priority);
        const ctx = sModeContext(hart_id);
        const word_off = enable_base + ctx * enable_stride + (@as(usize, irq_id) / 32) * 4;
        const bit: u5 = @intCast(irq_id % 32);
        const cur = self.read32(word_off);
        self.write32(word_off, cur | (@as(u32, 1) << bit));
    }

    /// Disables external interrupt source `irq_id` for `hart_id`.
    pub fn disable(self: *const Plic, hart_id: u32, irq_id: u32) void {
        if (!self.initialized or irq_id == 0) return;
        const ctx = sModeContext(hart_id);
        const word_off = enable_base + ctx * enable_stride + (@as(usize, irq_id) / 32) * 4;
        const bit: u5 = @intCast(irq_id % 32);
        const cur = self.read32(word_off);
        self.write32(word_off, cur & ~(@as(u32, 1) << bit));
    }

    /// Claims a pending interrupt for `hart_id`, returning `null` if IRQ 0 (spurious).
    pub fn claimIrq(self: *const Plic, hart_id: u32) ?u32 {
        if (!self.initialized) return null;
        const ctx = sModeContext(hart_id);
        const irq = self.read32(context_base + ctx * context_stride + reg_claim_complete_off);
        return if (irq == 0) null else irq;
    }

    /// Completes handling of `irq_id` on `hart_id`.
    pub fn completeIrq(self: *const Plic, hart_id: u32, irq_id: u32) void {
        if (!self.initialized or irq_id == 0) return;
        const ctx = sModeContext(hart_id);
        self.write32(context_base + ctx * context_stride + reg_claim_complete_off, irq_id);
    }

    /// Returns a runtime `IrqController` VTable interface backed by this PLIC.
    pub fn asController(self: *Plic) controller.IrqController {
        return .{
            .ctx = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    inline fn sModeContext(hart_id: u32) usize {
        return @as(usize, hart_id) * 2 + 1;
    }

    inline fn read32(self: *const Plic, offset: usize) u32 {
        const ptr: *const volatile u32 = @ptrFromInt(self.virt_base + offset);
        return ptr.*;
    }

    inline fn write32(self: *const Plic, offset: usize, val: u32) void {
        const ptr: *volatile u32 = @ptrFromInt(self.virt_base + offset);
        ptr.* = val;
    }

    const vtable = controller.IrqController.VTable{
        .enableIrq = enableThunk,
        .disableIrq = disableThunk,
        .claim = claimThunk,
        .complete = completeThunk,
    };

    fn enableThunk(ctx: *anyopaque, hart_id: u32, irq_id: u32, priority: u32) void {
        const self: *Plic = @ptrCast(@alignCast(ctx));
        self.enable(hart_id, irq_id, priority);
    }

    fn disableThunk(ctx: *anyopaque, hart_id: u32, irq_id: u32) void {
        const self: *Plic = @ptrCast(@alignCast(ctx));
        self.disable(hart_id, irq_id);
    }

    fn claimThunk(ctx: *anyopaque, hart_id: u32) ?u32 {
        const self: *Plic = @ptrCast(@alignCast(ctx));
        return self.claimIrq(hart_id);
    }

    fn completeThunk(ctx: *anyopaque, hart_id: u32, irq_id: u32) void {
        const self: *Plic = @ptrCast(@alignCast(ctx));
        self.completeIrq(hart_id, irq_id);
    }
};

/// Global primary PLIC singleton discovered via FDT.
pub var primary: Plic = .{};

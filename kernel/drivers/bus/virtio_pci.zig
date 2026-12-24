//! Layer 3 modern VirtIO PCI transport. Only the BSP selects queues and
//! changes PCI configuration. After handoff each device owns its doorbells,
//! and a read of the ISR byte acknowledges a level-triggered INTx interrupt.

const pci = @import("pci.zig");
const layout = @import("pci_layout.zig");
const addr = @import("../../memory/addr.zig");
const kernel = @import("../../memory/kernel_space.zig");
const Access = pci.Access;
const Message = @import("../irq/layout.zig").Message;
const Binding = @import("msix.zig").Binding(Access);
const Mode = @import("cater_abi").native.PciInterrupt.Mode;

const memory_enable = 1 << 1;
const bus_master = 1 << 2;
const disable_intx = 1 << 10;
const no_vector = 0xffff;

/// Matches modern PCI IDs for Ethernet, block and entropy endpoints.
pub fn deviceId(endpoint: pci.Endpoint) ?u32 {
    if (endpoint.vendor != 0x1af4) return null;
    return switch (endpoint.device) {
        0x1041 => 1,
        0x1042 => 2,
        0x1044 => 4,
        else => null,
    };
}

fn regionBase(ep: pci.Endpoint, bars: *const [6]?layout.Bar, reg: layout.Region) !addr.PhysAddr {
    const bar = bars[reg.bar] orelse return error.UnassignedBar;
    if (!reg.fits(bar)) return error.InvalidRegion;
    const base = layout.translate(ep.windows, bar.base, bar.size) orelse return error.OutsideWindow;
    return base.add(reg.offset);
}

/// Mapped common, device-specific, interrupt and notification regions.
pub const Registers = struct {
    config: Access,
    original_command: u16,
    common: Access,
    device: ?Access,
    isr: Access,
    notify_base: addr.PhysAddr,
    caps: layout.Capabilities,
    doorbells: [2]Access = undefined,
    mode: Mode,
    message: ?Message,
    binding: ?Binding = null,
    quarantined: bool = false,

    /// Only enable MMIO after all required capabilities pass bounds checks.
    /// DMA remains disabled until the driver has posted its own queues.
    pub fn init(ep: pci.Endpoint, messages: *@import("../irq/layout.zig").Messages) !Registers {
        const id = deviceId(ep) orelse return error.Unsupported;
        const interrupt = id == 1 or id == 4;
        var buf: [256]u8 = undefined;
        ep.snapshot(&buf);
        const device_bytes: u32 = switch (id) {
            1 => 6,
            2 => 8,
            4 => 0,
            else => unreachable,
        };
        const caps = layout.Capabilities.parse(&buf, device_bytes) orelse return error.InvalidCapabilities;
        const message = if (interrupt and caps.msix != null) messages.reserve(ep.location.requester()) else null;
        if (interrupt and ep.irq == null and message == null) return error.NoInterrupt;
        const bars = ep.bars;
        const common = try regionBase(ep, &bars, caps.common);
        const device = if (caps.device) |region| try regionBase(ep, &bars, region) else null;
        const isr = try regionBase(ep, &bars, caps.isr);
        const notify = try regionBase(ep, &bars, caps.notify);
        if (!common.isAligned(4) or !notify.isAligned(2)) return error.InvalidRegion;
        if (device) |base| if (!base.isAligned(4)) return error.InvalidRegion;
        var regs = Registers{
            .config = ep.config,
            .original_command = ep.config.read(u16, 4),
            .common = .{ .base = try kernel.mapMmio(common, 56) },
            .device = if (device) |base| .{ .base = try kernel.mapMmio(base, device_bytes) } else null,
            .isr = .{ .base = try kernel.mapMmio(isr, 1) },
            .notify_base = notify,
            .caps = caps,
            .mode = if (interrupt) .intx else .polling,
            .message = if (interrupt) message else null,
        };
        if (regs.message != null) regs.binding = mapBinding(ep, &caps, regs.common);
        const command = (regs.original_command | memory_enable | disable_intx) & ~@as(u16, bus_master);
        ep.config.write(u16, 4, command);
        if (ep.config.read(u16, 4) != command) {
            ep.config.write(u16, 4, regs.original_command);
            return error.CommandRejected;
        }
        return regs;
    }

    fn mapBinding(ep: pci.Endpoint, caps: *const layout.Capabilities, common: Access) ?Binding {
        const msix = caps.msix orelse return null;
        if (!msix.usable(&ep.bars, caps)) return null;
        const base = regionBase(ep, &ep.bars, msix.table) catch return null;
        _ = regionBase(ep, &ep.bars, msix.pending) catch return null;
        if (!base.isAligned(8)) return null;
        return .{
            .config = ep.config,
            .common = common,
            .control = msix.control,
            .table = .{ .base = kernel.mapMmio(base, 16) catch return null },
        };
    }

    /// Select the receive or entropy queue before any queue is enabled.
    /// An unsuccessful write must leave all vector and command bits safe.
    pub fn selectInterrupt(self: *Registers, wire: ?u32) !u32 {
        if (self.binding) |binding| {
            const dest = self.message.?;
            const bound = binding.bind(dest) catch |err| {
                // A partial restore cannot safely re-enable firmware DMA.
                self.quarantined = true;
                return err;
            };
            if (bound) {
                self.mode = .msix;
                return dest.id;
            }
        }
        return wire orelse error.NoInterrupt;
    }

    /// Publish only after successful driver handoff. The inventory pointer
    /// belongs to the scanner and is never stored in the live transport.
    pub fn describe(self: *const Registers, ep: pci.Endpoint, source: ?u32) void {
        const info = ep.binding;
        info.vectors = if (self.caps.msix) |msix| msix.vectors else 0;
        info.source = source orelse {
            info.mode = .polling;
            return;
        };
        if (self.message != null and info.source == self.message.?.id) {
            info.mode = .msix;
            info.vector = 0;
            info.queue = 0;
            return;
        }
        info.mode = .intx;
        info.fallback = if (self.caps.msix == null)
            .absent
        else if (self.message == null)
            .unavailable
        else if (self.binding == null)
            .invalid
        else
            .rejected;
    }

    /// Restores command bits when the driver declines an endpoint before DMA.
    pub fn abandon(self: *const Registers) void {
        if (!self.quarantined) self.config.write(u16, 4, self.original_command);
    }

    /// Uses exactly the 8-bit common status field.
    pub fn status(self: *const Registers) u8 {
        return self.common.read(u8, 20);
    }

    /// Updates only device status, leaving config_generation untouched.
    pub fn setStatus(self: *const Registers, value: u8) void {
        self.common.write(u8, 20, value);
    }

    /// Reads one selected 32-bit feature word.
    pub fn features(self: *const Registers, page: u32) u32 {
        self.common.write(u32, 0, page);
        return self.common.read(u32, 4);
    }

    /// Publishes one feature word before FEATURES_OK.
    pub fn accept(self: *const Registers, page: u32, value: u32) void {
        self.common.write(u32, 8, page);
        self.common.write(u32, 12, value);
    }

    /// Validates queue capacity and maps only the selected 16-bit doorbell.
    pub fn checkQueue(self: *Registers, index: u16, size: u16) !void {
        const c = self.common;
        if (index >= self.doorbells.len or index >= c.read(u16, 18)) return error.QueueUnavailable;
        c.write(u16, 22, index);
        if (c.read(u16, 28) != 0 or c.read(u16, 24) < size) return error.QueueUnavailable;
        const off = self.caps.doorbell(c.read(u16, 30)) orelse return error.InvalidDoorbell;
        self.doorbells[index] = .{ .base = try kernel.mapMmio(self.notify_base.add(off), 2) };
    }

    fn writeAddress(self: *const Registers, offset: u64, pa: addr.PhysAddr) void {
        self.common.write(u32, offset, @truncate(pa.value));
        self.common.write(u32, offset + 4, @truncate(pa.value >> 32));
    }

    /// Installs all physical ring addresses before enabling this queue.
    pub fn attach(self: *const Registers, index: u16, size: u16, desc: addr.PhysAddr, driver: addr.PhysAddr, device: addr.PhysAddr) void {
        self.common.write(u16, 22, index);
        self.common.write(u16, 24, size);
        if (self.mode != .msix or index != 0) self.common.write(u16, 26, no_vector);
        self.writeAddress(32, desc);
        self.writeAddress(40, driver);
        self.writeAddress(48, device);
        self.common.write(u16, 28, 1);
    }

    /// Enable bus mastering after setup. Poll-only devices keep INTx masked.
    pub fn enable(self: *const Registers) void {
        if (self.mode != .msix) self.common.write(u16, 16, no_vector);
        const command = self.original_command | memory_enable | bus_master;
        self.config.write(u16, 4, if (self.mode == .intx) command & ~@as(u16, disable_intx) else command | disable_intx);
    }
};

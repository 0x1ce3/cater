//! Layer 3 PC interrupt routing. The BSP is the sole writer of the IOAPIC
//! selector and window. ISA inputs are edge triggered, PCI pins level high.
//! Local APIC vectors for MSI-X never share an IOAPIC redirection entry.

const std = @import("std");
const layout = @import("../bus/irq_layout.zig");
const addr = @import("../../memory/addr.zig");

/// Leave room between the last Q35 input and the first dedicated message.
pub const first_message = 32;
/// Maximum inclusive device source for this boot-time allocation.
pub const last_message = first_message + @import("cater_abi").native.irq_capacity - 1;

const mask = 1 << 16;
const level = 1 << 15;

fn redirection(id: u32) u32 {
    return 0x10 + 2 * id;
}

/// Map the physical xAPIC ID into the destination field of each PCI write.
pub fn messages(base: addr.PhysAddr, destination: u8, offset: u8) layout.Messages {
    return .{
        .address = base.add(@as(u64, destination) << 12),
        .next = first_message,
        .limit = last_message,
        .data_offset = offset,
    };
}

/// Instantiate the MMIO adapter with the HAL's local interrupt interface.
pub fn IoApic(comptime Registers: type, comptime Local: type) type {
    return struct {
        regs: Registers,
        last: u32,

        const Self = @This();

        fn store(self: Self, index: u32, value: u32) void {
            self.regs.write(0, index);
            self.regs.write(0x10, value);
        }

        /// Quiesce all pins before publishing any route to the boot CPU.
        pub fn init(regs: Registers) !Self {
            regs.write(0, 1);
            const last = (regs.read(0x10) >> 16) & 0xff;
            if (last != 23) return error.InvalidIoApic;
            const self: Self = .{ .regs = regs, .last = last };
            for (0..last + 1) |i| self.store(redirection(@intCast(i)), mask);
            return self;
        }

        /// Per-CPU LAPIC setup belongs to the HAL, outside the shared domain.
        pub fn initHart(_: Self, _: u16) void {}

        /// Publish the destination before unmasking the low word.
        pub fn enable(self: *Self, target: u16, id: u32, _: u32) void {
            if (id > self.last) return;
            const index = redirection(id);
            self.store(index + 1, @as(u32, target) << 24);
            const trigger: u32 = if (id < 16) 0 else level;
            self.store(index, trigger | (Local.external_base + id));
        }

        /// The device masks its own MSI-X table entries.
        pub fn disable(self: *Self, _: u16, id: u32) void {
            if (id <= self.last) self.store(redirection(id), mask);
        }

        /// Each IDT entry conveys one source. Never poll the IOAPIC window.
        pub fn claim(_: Self, _: u16) ?u32 {
            return Local.takeSource();
        }

        /// The outer interrupt handler issues one EOI after servicing clients.
        pub fn complete(_: Self, _: u16, _: u32) void {}
    };
}

test "IOAPIC routes ISA edges and PCI levels without aliasing MSI-X vectors" {
    const Bank = struct {
        selected: u32 = 0,
        values: [64]u32 = @splat(0),
        fn write(self: *@This(), offset: usize, value: u32) void {
            if (offset == 0) self.selected = value else self.values[self.selected] = value;
        }
        fn read(self: *@This(), _: usize) u32 {
            return self.values[self.selected];
        }
    };
    var bank: Bank = .{};
    const Controller = IoApic(*Bank, struct {
        const external_base = 48;
    });
    try std.testing.expectError(error.InvalidIoApic, Controller.init(&bank));
    bank.values[1] = 23 << 16;
    var hw = try Controller.init(&bank);
    try std.testing.expectEqual(mask, bank.values[redirection(23)]);
    hw.enable(2, 4, 1);
    try std.testing.expectEqual(52, bank.values[redirection(4)]);
    hw.enable(2, 21, 1);
    try std.testing.expectEqual(level | 69, bank.values[redirection(21)]);
    try std.testing.expectEqual(2 << 24, bank.values[redirection(21) + 1]);
    hw.disable(2, 21);
    try std.testing.expectEqual(mask, bank.values[redirection(21)]);
    var pool = messages(.fromInt(0x1200000), 2, 48);
    const msg = pool.reserve(0x100).?;
    try std.testing.expectEqual(0x1202000, msg.address.value);
    try std.testing.expectEqual(first_message, msg.id);
    try std.testing.expectEqual(80, msg.event.?);
    pool.commit(first_message);
    try std.testing.expectEqual(81, pool.reserve(0x200).?.event.?);
}

//! Layer 3 PCI MSI-X setup for VirtIO. Only the BSP may bind a reset
//! device, with INTx and bus mastering disabled. Queue zero is the sole
//! interrupt producer. All writes complete before the next readback.

const std = @import("std");
const Message = @import("../irq/layout.zig").Message;

const function_mask: u16 = 1 << 14;
const enabled: u16 = 1 << 15;
const vector_mask: u32 = 1;
const no_vector: u16 = 0xffff;
const table_control = 12;
const config_vector = 16;
const queue_select = 22;
const queue_vector = 26;

/// The mapped table spans just one entry. Reset unmaps all VirtIO events.
/// A clean failure allows INTx. A failed restore must stop the probe.
pub fn Binding(comptime Io: type) type {
    return struct {
        const Self = @This();
        config: Io,
        common: Io,
        table: Io,
        control: u8,

        fn change(io: Io, comptime T: type, offset: u64, value: T) bool {
            io.write(T, offset, value);
            return io.read(T, offset) == value;
        }

        fn program(self: Self, control: u16, previous: u32, dest: Message) bool {
            if (!change(self.table, u32, table_control, previous | vector_mask)) return false;
            if (!change(self.table, u32, 0, @truncate(dest.address.value)) or
                !change(self.table, u32, 4, @truncate(dest.address.value >> 32)) or
                !change(self.table, u32, 8, dest.event orelse dest.id)) return false;
            // Leave configuration notifications and polled TX unmapped.
            if (!change(self.common, u16, config_vector, no_vector) or
                !change(self.common, u16, queue_select, 0) or
                !change(self.common, u16, queue_vector, 0)) return false;
            if (!change(self.table, u32, table_control, previous & ~vector_mask)) return false;
            return change(self.config, u16, self.control, (control | enabled) & ~function_mask);
        }

        fn restore(self: Self, control: u16, words: [4]u32) bool {
            // Never rewrite the message address while the entry is live.
            if (!change(self.config, u16, self.control, control | enabled | function_mask)) {
                _ = change(self.config, u16, self.control, control & ~enabled);
                return false;
            }
            var ok = change(self.common, u16, queue_select, 0) and change(self.common, u16, queue_vector, no_vector);
            if (!change(self.table, u32, table_control, words[3] | vector_mask)) ok = false;
            for (words, 0..) |value, i| {
                if (!change(self.table, u32, i * 4, value)) ok = false;
            }
            return change(self.config, u16, self.control, control) and ok;
        }

        /// Bind vector zero and verify both the table and the queue selector.
        pub fn bind(self: Self, dest: Message) !bool {
            const control = self.config.read(u16, self.control);
            if (control & enabled != 0) return error.AlreadyEnabled;
            if (!change(self.config, u16, self.control, control | enabled | function_mask)) {
                if (!change(self.config, u16, self.control, control)) return error.MsixRestore;
                return false;
            }
            var words: [4]u32 = undefined;
            for (&words, 0..) |*word, i| word.* = self.table.read(u32, i * 4);
            if (self.program(control, words[3], dest)) return true;
            if (!self.restore(control, words)) return error.MsixRestore;
            return false;
        }
    };
}

const expect = std.testing.expect;
const Model = struct {
    ctrl: u16 = 2,
    entry: [4]u32 = .{ 0xfee00000, 13, 77, 1 },
    selected: u16 = 1,
    vector: u16 = no_vector,
    attempts: usize = 0,
    reject_at: ?usize = null,
    refuse_restore: bool = false,
    torn: bool = false,

    const Port = struct {
        hw: *Model,
        space: enum { config, common, table },

        fn read(self: Port, comptime T: type, offset: u64) T {
            const m = self.hw;
            switch (self.space) {
                .config => {
                    std.debug.assert(offset == 0x92 and T == u16);
                    return m.ctrl;
                },
                .common => {
                    std.debug.assert(T == u16);
                    return switch (offset) {
                        config_vector => no_vector,
                        queue_select => m.selected,
                        queue_vector => if (m.selected == 0) m.vector else no_vector,
                        else => unreachable,
                    };
                },
                .table => {
                    std.debug.assert(offset & 3 == 0 and T == u32);
                    return @intCast(m.entry[offset / 4]);
                },
            }
        }

        fn write(self: Port, comptime T: type, offset: u64, value: T) void {
            const m = self.hw;
            m.attempts += 1;
            if (m.reject_at == m.attempts) return;
            switch (self.space) {
                .config => {
                    std.debug.assert(offset == 0x92 and T == u16);
                    m.ctrl = @intCast(value);
                },
                .common => {
                    std.debug.assert(T == u16);
                    if (m.ctrl & (enabled | function_mask) != enabled | function_mask) m.torn = true;
                    switch (offset) {
                        config_vector => std.debug.assert(value == no_vector),
                        queue_select => m.selected = @intCast(value),
                        queue_vector => {
                            std.debug.assert(m.selected == 0);
                            m.vector = @intCast(value);
                        },
                        else => unreachable,
                    }
                },
                .table => {
                    std.debug.assert(offset & 3 == 0 and T == u32);
                    if (m.ctrl & function_mask == 0 or (offset != table_control and m.entry[3] & 1 == 0)) m.torn = true;
                    if (m.refuse_restore and offset == 8 and value == 77) return;
                    m.entry[offset / 4] = value;
                },
            }
        }
    };

    fn binding(self: *Model) Binding(Port) {
        return .{
            .control = 0x92,
            .config = .{ .hw = self, .space = .config },
            .common = .{ .hw = self, .space = .common },
            .table = .{ .hw = self, .space = .table },
        };
    }
};

const destination: Message = .{ .address = .fromInt(0x1_2800_4000), .id = 97 };

test "MSI-X maps only queue zero and publishes a complete 64-bit address" {
    for ([_]u16{ 0, 1, 2047, function_mask | 3 }) |initial| {
        var model: Model = .{ .ctrl = initial };
        try expect(try model.binding().bind(destination));
        try expect(model.ctrl == (initial & ~function_mask) | enabled);
        try expect(model.selected == 0 and model.vector == 0 and !model.torn);
        try std.testing.expectEqualSlices(u32, &.{ 0x28004000, 1, 97, 0 }, &model.entry);
        try std.testing.expectError(error.AlreadyEnabled, model.binding().bind(destination));
    }
}

test "a translated MSI-X event is independent of its CPU interrupt identity" {
    var model: Model = .{};
    try expect(try model.binding().bind(.{ .address = destination.address, .id = 8192, .event = 0 }));
    try std.testing.expectEqual(0, model.entry[2]);
}

test "MSI-X refused writes and failed queue allocation restore the prior entry" {
    var good: Model = .{};
    try expect(try good.binding().bind(destination));
    for (1..good.attempts + 1) |step| {
        var model: Model = .{ .reject_at = step, .entry = .{ 0x1000, 0, 33, 0 } };
        const original = model.entry;
        if (try model.binding().bind(destination)) {
            // The config notification mapping was already disabled at reset.
            try expect(step == 6);
        } else {
            try expect(model.vector == no_vector and model.ctrl == 2);
            try std.testing.expectEqualSlices(u32, &original, &model.entry);
        }
        try expect(!model.torn);
    }
}

test "MSI-X rollback failures prevent fallback with a partially changed table" {
    var model: Model = .{ .reject_at = 8, .refuse_restore = true };
    try std.testing.expectError(error.MsixRestore, model.binding().bind(destination));
    try expect(model.ctrl == 2 and model.vector == no_vector and !model.torn);
}

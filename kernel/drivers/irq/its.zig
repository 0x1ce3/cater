//! Layer 3 GICv3 interrupt translation service for coherent PCI hosts.
//! The BSP owns collection zero, command submission and LPI configuration.
//! Page tables, the command queue and event records live for the whole boot.
//! Changing a live LPI requires masked local IRQs and a completed SYNC.

const std = @import("std");
const hal = @import("../../hal/hal.zig");
const frame = @import("../../memory/frame.zig");
const kernel = @import("../../memory/kernel_space.zig");
const PhysAddr = @import("../../memory/addr.zig").PhysAddr;
const capacity = @import("cater_abi").native.irq_capacity;
const layout = @import("../bus/irq_layout.zig");
const fdt = @import("../bus/fdt.zig");

/// LPIs occupy a separate namespace above the GIC's wired sources.
pub const first = 8192;
/// The kernel binds at most one event per interrupt-producing device.
pub const last = first + capacity - 1;

/// Discovery accepts one enabled ITS belonging to the active distributor.
pub const Resource = struct {
    handle: u32,
    base: PhysAddr,

    /// Validate the MSI namespace and both ITS register frames.
    pub fn discover(tree: fdt.DeviceTree, distributor: c_int) ?Resource {
        const node = tree.nextCompatible(null, "arm,gic-v3-its") orelse return null;
        if (!tree.isChild(node, distributor) or tree.getProperty(node, "msi-controller") == null or
            tree.single(node, "#msi-cells") != 1) return null;
        const handle = tree.single(node, "phandle") orelse return null;
        const reg = tree.readSingleReg(node) catch return null;
        if (handle == 0 or handle == 0xffffffff or reg.size < 0x20000 or
            !reg.phys_base.isAligned(65536) or reg.phys_base.value > std.math.maxInt(u64) - reg.size) return null;
        return .{ .handle = handle, .base = reg.phys_base };
    }
};

const valid: u64 = 1 << 63;
const inner_shareable: u64 = 1 << 10;
const table_flags = valid | inner_shareable | (@as(u64, 7) << 59);
const lpi_flags = inner_shareable | (7 << 7);
const command_base = 0x80;
const writer = 0x88;
const reader = 0x90;
const table_base = 0x100;
const translator = 0x10040;

// A 14-bit interrupt namespace needs 8192 property bytes. The pending
// table must have 64 KiB alignment even with fewer than 64 KiB of bits.
const properties = 0x10000;
const commands = 0x12000;
const collection = 0x13000;
const translations = 0x14000;
const entry_stride = 256;
const state_order = 5;
const devices_order = 8;

const Command = [4]u64;
const Opcode = enum(u8) { sync = 5, mapd = 8, mapc = 9, mapti = 10, inv = 12, discard = 15 };

fn command(op: Opcode, requester: u16, arg: u64, target: u64) Command {
    return .{ (@as(u64, requester) << 32) | @backingInt(op), arg, target, 0 };
}

fn targetAddress(typer: u64, rd_type: u32, physical: PhysAddr) u64 {
    if (typer & (1 << 19) != 0) return physical.value;
    return (@as(u64, rd_type) & 0xffff00) << 8;
}

/// Bind an ITS to the winning GIC redistributor and to the driver's MMIO accessors.
pub fn Its(comptime Registers: type) type {
    return struct {
        const Self = @This();
        regs: Registers,
        resource: Resource,
        state: PhysAddr,
        target: u64,
        cursor: usize = 0,
        devices: [capacity]u16 = @splat(0),

        /// Set up a flat table for every PCI requester, plus one collection.
        /// Never replace a firmware-owned translation service or LPI table.
        pub fn init(resource: Resource, rd: Registers, offset: usize, physical: PhysAddr) !Self {
            const regs = Registers{ .base = try kernel.mapMmio(resource.base, 65536) };
            const typer = regs.read64(8);
            const rd_type = rd.read(offset + 8);
            if (typer & 1 == 0 or (typer >> 13) & 31 < 15 or rd_type & 1 == 0) return error.UnsupportedTranslation;
            if (regs.read(0) & 1 != 0 or rd.read(offset) & 1 != 0) return error.ControllerBusy;
            const state = frame.allocPages(state_order) orelse return error.OutOfMemory;
            errdefer frame.freePages(state, state_order);
            const table = frame.allocPages(devices_order) orelse return error.OutOfMemory;
            errdefer frame.freePages(table, devices_order);
            @memset(state.toManyPtr(u8)[0 .. 4096 << state_order], 0);
            @memset(table.toManyPtr(u8)[0 .. 4096 << devices_order], 0);
            var device_table = false;
            var collection_table = false;
            for (0..8) |i| {
                const reg = table_base + 8 * i;
                const desc = regs.read64(reg);
                const kind = (desc >> 56) & 7;
                if (kind != 1 and kind != 4) continue;
                const entry_bytes = 1 + ((desc >> 48) & 31);
                const addr = if (kind == 1) table else state.add(collection);
                const pages = if (kind == 1) 16 * entry_bytes else 1;
                if (pages > 256) return error.UnsupportedDeviceTable;
                const value = addr.value | table_flags | (pages - 1);
                regs.write64(reg, value);
                // Reject indirect tables, different granules or a truncated span.
                if ((regs.read64(reg) ^ value) & 0xc000ffffffffffff != 0) return error.TableRejected;
                if (kind == 1) device_table = true else collection_table = true;
            }
            if (!device_table or !collection_table) return error.MissingTables;
            regs.write64(command_base, state.add(commands).value | table_flags);
            regs.write64(writer, 0);
            rd.write64(offset + 0x70, state.add(properties).value | lpi_flags | 13);
            rd.write64(offset + 0x78, state.value | lpi_flags);
            if (rd.read(offset + 0x70) & 31 != 13) return error.UnsupportedLpiWidth;
            rd.write(offset, rd.read(offset) | 1);
            regs.write(0, 1);
            var self: Self = .{
                .regs = regs,
                .resource = resource,
                .state = state,
                .target = targetAddress(typer, rd_type, physical),
            };
            self.submit(command(.mapc, 0, 0, self.target | valid));
            self.sync();
            return self;
        }

        fn submit(self: *Self, cmd: Command) void {
            // One command in flight. A stalled translator must never cause a
            // live ITT to be reused by another endpoint.
            self.state.add(commands + self.cursor).toPtr(Command).* = cmd;
            self.cursor = (self.cursor + @sizeOf(Command)) % 4096;
            self.regs.write64(writer, self.cursor);
            for (0..1000000) |_| {
                const progress = self.regs.read64(reader);
                if (progress == self.cursor) return;
                if (progress & 1 != 0) break;
                hal.Cpu.pause();
            }
            @panic("ITS command did not complete");
        }

        fn sync(self: *Self) void {
            self.submit(command(.sync, 0, 0, self.target));
        }

        /// PCI hosts may target only the controller declared by their MSI map.
        pub fn messages(self: *Self, parent: u32) layout.Messages {
            if (parent != self.resource.handle) return .{};
            return .{
                .address = self.resource.base.add(translator),
                .next = first,
                .limit = last,
                .translator = .{ .ctx = self, .map = map, .unmap = unmap },
            };
        }

        fn map(ctx: *anyopaque, requester: u16, id: u32) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const slot = id - first;
            const itt = self.state.add(translations + entry_stride * slot);
            @memset(itt.toManyPtr(u8)[0..entry_stride], 0);
            // Size zero describes two events. Only event zero is mapped.
            self.submit(command(.mapd, requester, 0, itt.value | valid));
            self.submit(command(.mapti, requester, @as(u64, id) << 32, 0));
            self.sync();
            self.devices[slot] = requester;
            return true;
        }

        fn unmap(ctx: *anyopaque, requester: u16) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.submit(command(.discard, requester, 0, 0));
            self.submit(command(.mapd, requester, 0, 0));
            self.sync();
        }

        /// Update one LPI's property byte, then invalidate its cached state.
        pub fn setEnabled(self: *Self, id: u32, enabled: bool) void {
            std.debug.assert(id >= first and id <= last);
            const slot = id - first;
            self.state.add(properties + slot).toPtr(u8).* = 0x82 | @as(u8, @intFromBool(enabled));
            self.submit(command(.inv, self.devices[slot], 0, 0));
            self.sync();
        }
    };
}

test "ITS queue commands separate requester, event, LPI and redistributor target" {
    const t = std.testing;
    const pa = PhysAddr.fromInt(0x1_ffff_0000);
    try t.expectEqual(pa.value, targetAddress(1 << 19, 0x2100, pa));
    try t.expectEqual(0x210000, targetAddress(0, 0x2100, pa));
    try t.expectEqual(Command{ 0x03000000000a, 0x200100000000, 0, 0 }, command(.mapti, 0x300, 8193 << 32, 0));
    try t.expectEqual(Command{ 9, 0, 0x80000001ffff0000, 0 }, command(.mapc, 0, 0, pa.value | valid));
    try t.expect(translations + capacity * entry_stride <= 4096 << state_order);
}

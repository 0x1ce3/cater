//! Layer 3 firmware selection for wired supervisor interrupt domains.
//! The boot CPU resolves each topology entry before touching any register.
//! A machine-level domain or an incomplete set of harts is never activated.

const std = @import("std");
const fdt = @import("../bus/fdt.zig");
const percpu = @import("../../core/percpu.zig");
const layout = @import("layout.zig");
const Kind = @import("cater_abi").native.IrqKind;

/// Validated controller resources, indexed by Cater CPU number.
pub const Probe = struct {
    kind: Kind,
    domain: layout.Routing,
    reg: fdt.RegRange,
    contexts: [percpu.max_cpus]u16 = @splat(0),
    files: ?layout.Files = null,
    redistributor: ?fdt.RegRange = null,
    timer: ?u32 = null,
    translation: ?@import("its.zig").Resource = null,
    lpi_limit: u16 = 0,
    lapic: ?@import("../../memory/addr.zig").PhysAddr = null,
    edge: std.bit_set.Static(1024) = .empty,

    /// Highest identity actually supported by the active message controller.
    pub fn messageLimit(self: *const Probe) u16 {
        if (self.lapic != null) return @import("ioapic.zig").last_message;
        return if (self.files) |files| files.identities else self.lpi_limit;
    }

    /// Match only enabled CPU-local supervisor targets. Device tree order
    /// can differ from both Limine CPU order and hardware identifiers.
    pub fn discover(tree: fdt.DeviceTree) ?Probe {
        if (@import("../../hal/hal.zig").Gic != void) return @import("gicv3.zig").discover(tree);
        for ([_][:0]const u8{ "riscv,plic0", "sifive,plic-1.0.0", "riscv,aplic" }) |compat| {
            var cursor: ?c_int = null;
            while (tree.nextCompatible(cursor, compat)) |node| {
                cursor = node;
                if (parse(tree, node, std.mem.eql(u8, compat, "riscv,aplic"))) |result| return result;
            }
        }
        return null;
    }

    fn parse(tree: fdt.DeviceTree, node: c_int, aia: bool) ?Probe {
        const handle = tree.single(node, "phandle") orelse return null;
        const count = tree.single(node, if (aia) "riscv,num-sources" else "riscv,ndev") orelse return null;
        const cells: u8 = if (aia) 2 else 1;
        if (handle == 0 or handle == 0xffffffff or count == 0 or count > 1023 or
            tree.single(node, "#address-cells") != 0 or tree.single(node, "#interrupt-cells") != cells or
            tree.getProperty(node, "interrupt-controller") == null) return null;
        const reg = tree.readSingleReg(node) catch return null;
        if (!reg.phys_base.isAligned(4096) or reg.size < 4096 or reg.size % 4096 != 0 or
            reg.phys_base.value > std.math.maxInt(u64) - reg.size) return null;
        var result: Probe = .{
            .kind = if (aia) .aplic else .plic,
            .domain = .{ .phandle = handle, .cells = cells, .sources = @intCast(count) },
            .reg = reg,
        };
        var target = node;
        if (aia and tree.getProperty(node, "msi-parent") != null) {
            if (tree.getProperty(node, "interrupts-extended") != null) return null;
            const parent = tree.single(node, "msi-parent") orelse return null;
            var cursor: ?c_int = null;
            while (tree.nextCompatible(cursor, "riscv,imsics")) |imsic| {
                cursor = imsic;
                if (tree.single(imsic, "phandle") != parent) continue;
                target = imsic;
                result.kind = .imsic;
                result.files = readFiles(tree, imsic, parent, count) orelse return null;
                break;
            } else return null;
        }
        const extended = tree.getProperty(target, "interrupts-extended") orelse return null;
        for (0..percpu.totalCount()) |cpu| {
            const hart = percpu.byId(@intCast(cpu)).arch_id;
            const local = tree.cpuInterruptHandle(hart, result.files != null) orelse return null;
            const index = layout.context(extended, local) orelse return null;
            if (std.mem.indexOfScalar(u16, result.contexts[0..cpu], index) != null) return null;
            const size = layout.extent(result.kind, index, count) orelse return null;
            if (reg.size < size) return null;
            if (result.files) |files| _ = files.page(index) orelse return null;
            result.contexts[cpu] = index;
        }
        return result;
    }

    fn readFiles(tree: fdt.DeviceTree, node: c_int, handle: u32, count: u32) ?layout.Files {
        // The QEMU target has one contiguous supervisor hart group.
        if (tree.getProperty(node, "msi-controller") == null or tree.single(node, "#interrupt-cells") != 0 or
            tree.getProperty(node, "interrupt-controller") == null or
            (tree.getProperty(node, "riscv,group-index-bits") != null and tree.single(node, "riscv,group-index-bits") != 0)) return null;
        const ids = tree.single(node, "riscv,num-ids") orelse return null;
        const bits = if (tree.getProperty(node, "riscv,guest-index-bits") != null)
            tree.single(node, "riscv,guest-index-bits") orelse return null
        else
            0;
        if (bits > 6 or ids < count or ids > 2047) return null;
        const reg = tree.readSingleReg(node) catch return null;
        return .{ .handle = handle, .base = reg.phys_base, .size = reg.size, .guest_bits = @intCast(bits), .identities = @intCast(ids) };
    }
};

//! Safe Zig wrapper around `dtc/libfdt` for Flattened Device Tree discovery.
//!
//! Completely encapsulates all C calls to `libfdt` so platform drivers query
//! devices, MMIO `reg` regions, IRQ numbers, and CPU timebase frequencies
//! through bounds-checked Zig types without touching raw C pointers.

const std = @import("std");
const addr = @import("../../mm/addr.zig");

// Force linkage of the freestanding C string shim alongside libfdt.
comptime {
    _ = @import("../../lib/fdt_env/fdt_shim.zig");
}

extern fn fdt_check_header(fdt: *const anyopaque) callconv(.c) c_int;
extern fn fdt_path_offset(fdt: *const anyopaque, path: [*:0]const u8) callconv(.c) c_int;
extern fn fdt_node_offset_by_compatible(fdt: *const anyopaque, startoffset: c_int, compatible: [*:0]const u8) callconv(.c) c_int;
extern fn fdt_parent_offset(fdt: *const anyopaque, nodeoffset: c_int) callconv(.c) c_int;
extern fn fdt_getprop(fdt: *const anyopaque, nodeoffset: c_int, name: [*:0]const u8, lenp: ?*c_int) callconv(.c) ?[*]const u8;
extern fn fdt_address_cells(fdt: *const anyopaque, nodeoffset: c_int) callconv(.c) c_int;
extern fn fdt_size_cells(fdt: *const anyopaque, nodeoffset: c_int) callconv(.c) c_int;

/// Parsed MMIO register resource from a Device Tree `reg` property.
pub const RegRange = struct {
    phys_base: addr.PhysAddr,
    size: u64,
};

/// Errors produced during Device Tree validation or property lookup.
pub const FdtError = error{
    InvalidHeader,
    NotFound,
    InvalidProperty,
};

/// Validated, read-only handle to a Flattened Device Tree blob in virtual memory.
pub const DeviceTree = struct {
    blob: *const anyopaque,
    total_size: u32,

    /// Validates an FDT header at physical address `dtb_phys` (accessed via HHDM).
    pub fn initFromPhys(dtb_phys: addr.PhysAddr) FdtError!DeviceTree {
        const ptr: *const anyopaque = @ptrFromInt(@as(usize, @intCast(dtb_phys.toVirt().value)));
        if (fdt_check_header(ptr) != 0) return error.InvalidHeader;

        // Byte offset 4..8 of standard FDT header holds big-endian `totalsize`.
        const raw_bytes: [*]const u8 = @ptrCast(ptr);
        const total_size = std.mem.readInt(u32, raw_bytes[4..8], .big);
        return .{
            .blob = ptr,
            .total_size = total_size,
        };
    }

    /// Finds the first node matching any compatible string in `compat_list`.
    pub fn findFirstCompatible(self: DeviceTree, compat_list: []const [:0]const u8) ?c_int {
        for (compat_list) |compat| {
            const off = fdt_node_offset_by_compatible(self.blob, -1, compat.ptr);
            if (off >= 0) return off;
        }
        return null;
    }

    /// Returns the next enabled matching node. Start the scan with a null cursor.
    pub fn nextCompatible(self: DeviceTree, previous: ?c_int, compatible: [:0]const u8) ?c_int {
        var node = previous orelse -1;
        while (true) {
            node = fdt_node_offset_by_compatible(self.blob, node, compatible.ptr);
            if (node < 0) return null;
            const status = self.getProperty(node, "status") orelse return node;
            const value = std.mem.sliceTo(status, 0);
            if (std.mem.eql(u8, value, "okay") or std.mem.eql(u8, value, "ok")) return node;
        }
    }

    /// Reads the raw bytes of property `prop_name` on node `node_offset`.
    pub fn getProperty(self: DeviceTree, node_offset: c_int, prop_name: [:0]const u8) ?[]const u8 {
        var len: c_int = 0;
        const ptr = fdt_getprop(self.blob, node_offset, prop_name.ptr, &len) orelse return null;
        if (len < 0) return null;
        return ptr[0..@intCast(len)];
    }

    /// Reads a big-endian `u32` cell property from `node_offset`.
    pub fn readU32Property(self: DeviceTree, node_offset: c_int, prop_name: [:0]const u8) ?u32 {
        const bytes = self.getProperty(node_offset, prop_name) orelse return null;
        if (bytes.len < 4) return null;
        return std.mem.readInt(u32, bytes[0..4], .big);
    }

    /// Parses the first `(address, size)` tuple from a node's `reg` property respecting parent cell sizes.
    pub fn readFirstReg(self: DeviceTree, node_offset: c_int) FdtError!RegRange {
        const parent = fdt_parent_offset(self.blob, node_offset);
        const addr_cells: usize = if (parent >= 0) blk: {
            const c = fdt_address_cells(self.blob, parent);
            break :blk if (c > 0) @intCast(c) else 2;
        } else 2;
        const size_cells: usize = if (parent >= 0) blk: {
            const c = fdt_size_cells(self.blob, parent);
            break :blk if (c > 0) @intCast(c) else 2;
        } else 2;

        const prop = self.getProperty(node_offset, "reg") orelse return error.NotFound;
        const entry_bytes = (addr_cells + size_cells) * 4;
        if (prop.len < entry_bytes) return error.InvalidProperty;

        const base = readBeCells(prop[0 .. addr_cells * 4], addr_cells);
        const size = readBeCells(prop[addr_cells * 4 .. entry_bytes], size_cells);
        return .{
            .phys_base = addr.PhysAddr.fromInt(base),
            .size = size,
        };
    }

    /// Reads the RISC-V `/cpus` `timebase-frequency` in Hz (returns `null` if absent).
    pub fn readTimebaseFrequency(self: DeviceTree) ?u64 {
        const cpus_off = fdt_path_offset(self.blob, "/cpus");
        if (cpus_off < 0) return null;
        if (self.readU32Property(cpus_off, "timebase-frequency")) |hz| {
            return hz;
        }
        return null;
    }

    /// Reads the first interrupt ID cell from a node's `interrupts` property.
    pub fn readFirstInterrupt(self: DeviceTree, node_offset: c_int) ?u32 {
        return self.readU32Property(node_offset, "interrupts");
    }
};

fn readBeCells(bytes: []const u8, cells: usize) u64 {
    var acc: u64 = 0;
    for (0..cells) |i| {
        const off = i * 4;
        const word = std.mem.readInt(u32, bytes[off..][0..4], .big);
        acc = (acc << 32) | word;
    }
    return acc;
}

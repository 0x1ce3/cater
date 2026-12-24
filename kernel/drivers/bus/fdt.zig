//! Safe Zig wrapper around `dtc/libfdt` for Flattened Device Tree discovery.
//!
//! Completely encapsulates all C calls to `libfdt` so platform drivers query
//! devices, MMIO `reg` regions, IRQ numbers, and CPU timebase frequencies
//! through bounds-checked Zig types without touching raw C pointers.

const std = @import("std");
const routing = @import("../irq/layout.zig");
const addr = @import("../../memory/addr.zig");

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

    /// Finds the first enabled node matching any compatible string in `compat_list`.
    pub fn findFirstCompatible(self: DeviceTree, compat_list: []const [:0]const u8) ?c_int {
        for (compat_list) |compat| {
            if (self.nextCompatible(null, compat)) |off| return off;
        }
        return null;
    }

    /// Returns the next enabled matching node. Start the scan with a null cursor.
    pub fn nextCompatible(self: DeviceTree, previous: ?c_int, compatible: [:0]const u8) ?c_int {
        var node = previous orelse -1;
        while (true) {
            node = fdt_node_offset_by_compatible(self.blob, node, compatible.ptr);
            if (node < 0) return null;
            if (self.enabled(node)) return node;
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

    /// Verify the direct parent before interpreting a controller's child registers.
    pub fn isChild(self: DeviceTree, child: c_int, parent: c_int) bool {
        return parent >= 0 and fdt_parent_offset(self.blob, child) == parent;
    }

    /// Parses the first `(address, size)` tuple from a node's `reg` property respecting parent cell sizes.
    pub fn readFirstReg(self: DeviceTree, node_offset: c_int) FdtError!RegRange {
        return self.regRange(node_offset, 0, false);
    }

    /// Read a specific region from a multi-range device such as a GIC.
    pub fn readReg(self: DeviceTree, node: c_int, index: usize) FdtError!RegRange {
        return self.regRange(node, index, false);
    }

    /// Controllers that support only one contiguous region must reject
    /// extra groups instead of computing destinations in the wrong range.
    pub fn readSingleReg(self: DeviceTree, node_offset: c_int) FdtError!RegRange {
        return self.regRange(node_offset, 0, true);
    }

    fn regRange(self: DeviceTree, node_offset: c_int, index: usize, single_range: bool) FdtError!RegRange {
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
        if (addr_cells > 2 or size_cells > 2 or prop.len % entry_bytes != 0 or
            index >= prop.len / entry_bytes or (single_range and prop.len != entry_bytes)) return error.InvalidProperty;
        const row = prop[index * entry_bytes ..][0..entry_bytes];
        const base = readBeCells(row[0 .. addr_cells * 4], addr_cells);
        const size = readBeCells(row[addr_cells * 4 ..], size_cells);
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

    fn enabled(self: DeviceTree, node: c_int) bool {
        const status = self.getProperty(node, "status") orelse return true;
        const value = std.mem.sliceTo(status, 0);
        return std.mem.eql(u8, value, "okay") or std.mem.eql(u8, value, "ok");
    }

    /// Read exactly one 32-bit property without accepting a cell list.
    pub fn single(self: DeviceTree, node: c_int, name: [:0]const u8) ?u32 {
        const bytes = self.getProperty(node, name) orelse return null;
        if (bytes.len != 4) return null;
        return std.mem.readInt(u32, bytes[0..4], .big);
    }

    /// Resolve the CPU-local controller by its parent hart's hardware ID.
    pub fn cpuInterruptHandle(self: DeviceTree, hart: u64, require_aia: bool) ?u32 {
        var cursor: ?c_int = null;
        var result: ?u32 = null;
        while (self.nextCompatible(cursor, "riscv,cpu-intc")) |node| {
            cursor = node;
            const cpu = fdt_parent_offset(self.blob, node);
            if (cpu < 0 or !self.enabled(cpu)) continue;
            const reg = self.getProperty(cpu, "reg") orelse continue;
            if (reg.len != 4 and reg.len != 8) continue;
            if (readBeCells(reg, reg.len / 4) != hart) continue;
            if (result != null or self.single(node, "#interrupt-cells") != 1 or
                self.getProperty(node, "interrupt-controller") == null) return null;
            if (require_aia and !routing.hasSupervisorAia(self.getProperty(cpu, "riscv,isa-extensions"), self.getProperty(cpu, "riscv,isa"))) return null;
            result = self.single(node, "phandle") orelse return null;
        }
        return result;
    }

    /// Decode a single wired source against the selected supervisor domain.
    pub fn readInterrupt(self: DeviceTree, node: c_int, domain: routing.Routing) ?u32 {
        const spec = self.getProperty(node, "interrupts") orelse return null;
        var current = node;
        while (current >= 0) : (current = fdt_parent_offset(self.blob, current)) {
            if (self.getProperty(current, "interrupt-parent") != null)
                return domain.decode(self.single(current, "interrupt-parent") orelse return null, spec);
        }
        return null;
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

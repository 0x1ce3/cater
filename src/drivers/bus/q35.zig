//! Layer 3 static Q35 resources from QEMU's DSDT. This bounded decoder
//! recognizes constant buffers and packages only. The BSP discards all AML
//! references after copying the root windows, APIC routes and shutdown type.

const std = @import("std");
const mem = std.mem;
const layout = @import("pci_layout.zig");

/// The resource template contains ordinary and prefetchable memory apertures.
pub const Root = struct {
    windows: [8]layout.Window = undefined,
    count: usize = 0,
    pins: layout.InterruptPins = @splat(@splat(0)),
    sleep_type: u3 = 0,

    fn add(self: *Root, comptime T: type, row: []const u8) !void {
        const width = @sizeOf(T);
        if (row.len != 3 + 5 * width) return error.InvalidDescriptor;
        // Only fixed, positive-decode memory producers with no translation.
        if (row[0] != 0) return;
        if (row[1] != 12 or row[2] & 1 == 0) return error.InvalidDescriptor;
        const base = mem.readInt(T, row[3 + width ..][0..width], .little);
        const end = mem.readInt(T, row[3 + 2 * width ..][0..width], .little);
        const offset = mem.readInt(T, row[3 + 3 * width ..][0..width], .little);
        const size = mem.readInt(T, row[3 + 4 * width ..][0..width], .little);
        if (size == 0 or offset != 0 or base > end or end - base != size - 1) return error.InvalidDescriptor;
        if (base < 1 << 20) return; // VGA compatibility aperture.
        if (self.count >= self.windows.len) return error.TooManyWindows;
        self.windows[self.count] = .{ .bus = base, .phys = .fromInt(base), .size = size, .prefetch = row[2] & 6 == 6 };
        self.count += 1;
    }

    fn ranges(self: *Root, resources: []const u8) !void {
        var it = Cursor{ .bytes = resources };
        while (it.bytes.len != 0) {
            const tag = try it.byte();
            if (tag == 0x79 and it.bytes.len == 1 and self.count > 0) return;
            if (tag & 0x80 == 0) {
                _ = try it.take(tag & 7);
                continue;
            }
            const size = try it.int(u16);
            const row = try it.take(size);
            switch (tag) {
                0x87 => try self.add(u32, row),
                0x8a => try self.add(u64, row),
                else => {},
            }
        }
        return error.MissingEndTag;
    }

    fn routes(self: *Root, dsdt: []const u8) !void {
        var links: [8]u8 = undefined;
        for (&links, 0..) |*id, i| {
            const name = "GSI".* ++ [_]u8{'A' + @as(u8, @intCast(i))} ++ "\x08_HID\x0c\x41\xd0\x0c\x0f".*;
            const link = try after(dsdt, &name);
            const crs = try buffer(link[0..@min(link.len, 96)], "\x08_CRS\x11");
            if (crs.len != 11 or !mem.eql(u8, crs[0..5], "\x89\x06\x00\x09\x01") or crs[9] != 0x79) return error.InvalidLink;
            const gsi = mem.readInt(u32, crs[5..9], .little);
            if (gsi < 16 or gsi > 23) return error.InvalidLink;
            id.* = @intCast(gsi);
        }
        // PRTA is QEMU's APIC-mode return value from PCI0._PRT.
        var source = Cursor{ .bytes = try after(dsdt, "\x08PRTA\x12") };
        var list = try source.package();
        const count = try list.byte();
        if (count != 128) return error.InvalidRouting;
        for (0..count) |_| {
            if (try list.byte() != 0x12) return error.InvalidRouting;
            var item = try list.package();
            if (try item.byte() != 4) return error.InvalidRouting;
            const address = try item.number();
            const pin = try item.number();
            const name = try item.take(4);
            if (address & 0xffff != 0xffff or address >> 16 >= 32 or pin >= 4 or
                !mem.eql(u8, name[0..3], "GSI") or name[3] < 'A' or name[3] > 'H' or
                try item.number() != 0 or item.bytes.len != 0) return error.InvalidRouting;
            const target = &self.pins[address >> 16][pin];
            if (target.* != 0) return error.InvalidRouting;
            target.* = links[name[3] - 'A'];
        }
        if (list.bytes.len != 0) return error.InvalidRouting;
    }
};

const Cursor = struct {
    bytes: []const u8,

    fn take(self: *Cursor, count: usize) ![]const u8 {
        if (count > self.bytes.len) return error.TruncatedAml;
        const result = self.bytes[0..count];
        self.bytes = self.bytes[count..];
        return result;
    }

    fn byte(self: *Cursor) !u8 {
        return (try self.take(1))[0];
    }

    fn int(self: *Cursor, comptime T: type) !T {
        const raw = try self.take(@sizeOf(T));
        return mem.readInt(T, raw[0..@sizeOf(T)], .little);
    }

    fn number(self: *Cursor) !u32 {
        return switch (try self.byte()) {
            0 => 0,
            1 => 1,
            0x0a => try self.byte(),
            0x0b => try self.int(u16),
            0x0c => try self.int(u32),
            else => error.DynamicAml,
        };
    }

    fn package(self: *Cursor) !Cursor {
        const head = try self.byte();
        const extra = head >> 6;
        var len: usize = if (extra == 0) head else head & 15;
        for (0..extra) |i| len |= @as(usize, try self.byte()) << @intCast(4 + 8 * i);
        if (len <= extra) return error.TruncatedAml;
        return .{ .bytes = try self.take(len - 1 - extra) };
    }
};

fn after(bytes: []const u8, pattern: []const u8) ![]const u8 {
    const pos = mem.indexOf(u8, bytes, pattern) orelse return error.MissingAmlObject;
    return bytes[pos + pattern.len ..];
}

fn buffer(bytes: []const u8, name: []const u8) ![]const u8 {
    var source = Cursor{ .bytes = try after(bytes, name) };
    var body = try source.package();
    const size = try body.number();
    if (size != body.bytes.len) return error.InvalidResourceLength;
    return body.bytes;
}

/// Read the Q35 root bridge, rejecting truncated or executable objects.
pub fn discover(dsdt: []const u8) !Root {
    var root = Root{};
    try root.ranges(try buffer(dsdt, "PCI0\x08_CRS\x11"));
    try root.routes(dsdt);
    var source = Cursor{ .bytes = try after(dsdt, "\x08_S5_\x12") };
    var s5 = try source.package();
    if (try s5.byte() < 2) return error.InvalidSleepType;
    const a = try s5.number();
    if (a > 7 or try s5.number() != a) return error.InvalidSleepType;
    root.sleep_type = @intCast(a);
    return root;
}

test "constant AML packages bound the complete advertised resource list" {
    const t = std.testing;
    try t.expectEqualStrings("abc", try buffer("XYZ\x47\x00\x0a\x03abc", "XYZ"));
    try t.expectError(error.TruncatedAml, buffer("XYZ\x47\x00\x0a\x03ab", "XYZ"));
    try t.expectError(error.InvalidResourceLength, buffer("XYZ\x05\x0a\x03ab", "XYZ"));
    try t.expectError(error.DynamicAml, buffer("XYZ\x03\x77\x00", "XYZ"));
    try t.expectError(error.MissingAmlObject, discover("PCI0"));
}

test "Q35 memory descriptors validate both endpoints and reject translation" {
    var root = Root{};
    var row: [23]u8 = @splat(0);
    row[1] = 12;
    row[2] = 1;
    mem.writeInt(u32, row[7..11], 0x200000, .little);
    mem.writeInt(u32, row[11..15], 0x3fffff, .little);
    mem.writeInt(u32, row[19..23], 0x200000, .little);
    try root.add(u32, &row);
    try std.testing.expectEqual(0x200000, root.windows[0].size);
    row[15] = 1;
    try std.testing.expectError(error.InvalidDescriptor, root.add(u32, &row));
    row[15] = 0;
    row[11] = 0;
    try std.testing.expectError(error.InvalidDescriptor, root.add(u32, &row));
}

//! Layer 3 intrusive local socket indexes. The transport lock serializes
//! every operation. Keys borrow only the stable storage inside a bound entry.
//! Numeric identities are unique for the lifetime of a boot.

const std = @import("std");
const abi = @import("../../abi/posix.zig");
const Address = abi.LocalAddress;

const Name = struct {
    inode: u64,
    kind: u32 = 0,
    name: []const u8 = "",

    fn init(address: *const Address, kind: u32, inode: u64) Name {
        // The filesystem chooses identity across rename and unlink. Abstract
        // addresses instead include the type and every supplied name byte.
        if (inode != 0) return .{ .inode = inode };
        return .{ .inode = 0, .kind = kind, .name = address.bytes()[3..] };
    }

    fn order(a: Name, b: Name) std.math.Order {
        if (a.inode != b.inode) return std.math.order(a.inode, b.inode);
        if (a.kind != b.kind) return std.math.order(a.kind, b.kind);
        return std.mem.order(u8, a.name, b.name);
    }
};

fn orderId(a: u64, b: u64) std.math.Order {
    return std.math.order(a, b);
}

const Identifiers = std.Treap(u64, orderId);
const Names = std.Treap(Name, Name.order);

/// Membership of a live endpoint. Accepted sockets have an address but
/// never register a second binding for their listener's name.
pub const Entry = struct {
    id_node: Identifiers.Node = undefined,
    name_node: Names.Node = undefined,
    address: Address = .{},
    bound: bool = false,

    /// Read the VFS identity only for a published pathname binding.
    pub fn inode(self: *const Entry) ?u64 {
        if (!self.bound or self.name_node.key.inode == 0) return null;
        return self.name_node.key.inode;
    }

    /// Advance in ascending endpoint ID order under the registry lock.
    pub fn next(self: *Entry) ?*Entry {
        return @fieldParentPtr("id_node", self.id_node.next() orelse return null);
    }
};

/// Separate the published name from the identity pinned by a connection.
pub const Registry = struct {
    ids: Identifiers = .{},
    names: Names = .{},
    next_auto: u20 = 0,

    /// Insert the socket's unique VFS identity before publishing its file.
    pub fn insert(self: *Registry, entry: *Entry, id: u64) void {
        var slot = self.ids.getEntryFor(id);
        std.debug.assert(slot.node == null);
        slot.set(&entry.id_node);
    }

    /// Remove both identities before releasing the endpoint's storage.
    pub fn remove(self: *Registry, entry: *Entry) void {
        if (entry.bound) {
            var binding = self.names.getEntryFor(entry.name_node.key);
            binding.set(null);
        }
        var slot = self.ids.getEntryFor(entry.id_node.key);
        slot.set(null);
    }

    /// An old connection cannot accidentally select a replacement listener.
    pub fn byId(self: *Registry, id: u64) ?*Entry {
        return @fieldParentPtr("id_node", self.ids.getEntryFor(id).node orelse return null);
    }

    /// Return the first strictly greater ID, even if the cursor has closed.
    pub fn afterId(self: *Registry, id: u64) ?*Entry {
        var cursor = self.ids.root;
        var found: ?*Identifiers.Node = null;
        while (cursor) |node| {
            if (node.key > id) {
                found = node;
                cursor = node.children[0];
            } else cursor = node.children[1];
        }
        return @fieldParentPtr("id_node", found orelse return null);
    }

    /// Look up a socket inode or a type-specific abstract name.
    pub fn lookup(self: *Registry, addr: *const Address, kind: u32, inode: u64) ?*Entry {
        if (addr.len == 2) return null;
        const slot = self.names.getEntryFor(Name.init(addr, kind, inode));
        return @fieldParentPtr("name_node", slot.node orelse return null);
    }

    /// Claim an address. Family-only binds allocate a five-digit hex name.
    pub fn bind(self: *Registry, entry: *Entry, addr: Address, kind: u32, inode: u64) !void {
        if (entry.address.len != 2) return error.InvalidArgument;
        if (addr.len != 2) return self.publish(entry, addr, kind, inode);
        for (0..1 << 20) |_| {
            const n = self.next_auto;
            self.next_auto +%= 1;
            var digits: [5]u8 = undefined;
            for (&digits, 0..) |*c, i| c.* = "0123456789abcdef"[(n >> @intCast((4 - i) * 4)) & 15];
            const candidate = Address.abstract(&digits) catch unreachable;
            self.publish(entry, candidate, kind, 0) catch continue;
            return;
        }
        return error.NoBufferSpace;
    }

    fn publish(self: *Registry, entry: *Entry, address: Address, kind: u32, inode: u64) error{AddressInUse}!void {
        entry.address = address;
        var slot = self.names.getEntryFor(Name.init(&entry.address, kind, inode));
        if (slot.node != null) {
            entry.address = .{};
            return error.AddressInUse;
        }
        slot.set(&entry.name_node);
        entry.bound = true;
    }
};

test "abstract lookup preserves type, embedded zeroes and automatic name collisions" {
    const t = std.testing;
    var registry = Registry{};
    var entries: [5]Entry = @splat(.{});
    for (&entries, 1..) |*entry, id| registry.insert(entry, id);
    defer for (&entries) |*entry| registry.remove(entry);
    const name = try Address.abstract("00000");
    const padded = try Address.abstract("00000\x00");
    try registry.bind(&entries[0], name, abi.SOCK_STREAM, 0);
    try registry.bind(&entries[1], name, abi.SOCK_DGRAM, 0);
    try registry.bind(&entries[2], padded, abi.SOCK_STREAM, 0);
    try t.expectError(error.AddressInUse, registry.bind(&entries[3], name, abi.SOCK_STREAM, 0));
    try registry.bind(&entries[3], .{}, abi.SOCK_STREAM, 0);
    try t.expectEqualSlices(u8, "00001", entries[3].address.bytes()[3..]);
    registry.next_auto = std.math.maxInt(u20);
    try registry.bind(&entries[4], .{}, abi.SOCK_STREAM, 0);
    try t.expectEqualSlices(u8, "fffff", entries[4].address.bytes()[3..]);
    try t.expectEqual(&entries[0], registry.lookup(&name, abi.SOCK_STREAM, 0).?);
    try t.expectEqual(&entries[1], registry.lookup(&name, abi.SOCK_DGRAM, 0).?);
    try t.expectEqual(&entries[2], registry.lookup(&padded, abi.SOCK_STREAM, 0).?);
}

test "pathname lookup follows the inode, and old peers retain their own identity" {
    const t = std.testing;
    var registry = Registry{};
    var old = Entry{};
    var replacement = Entry{};
    const address = try Address.pathname("/tmp/demo");
    const renamed = try Address.pathname("/tmp/service");
    registry.insert(&old, 11);
    registry.insert(&replacement, 12);
    try registry.bind(&old, address, abi.SOCK_STREAM, 41);
    try registry.bind(&replacement, address, abi.SOCK_STREAM, 42);
    try t.expectEqual(&old, registry.lookup(&renamed, abi.SOCK_DGRAM, 41).?);
    try t.expectEqual(&replacement, registry.lookup(&address, abi.SOCK_STREAM, 42).?);
    try t.expectEqual(&old, registry.afterId(0).?);
    try t.expectEqual(&replacement, old.next().?);
    try t.expectEqual(41, old.inode().?);
    registry.remove(&old);
    try t.expectEqual(&replacement, registry.afterId(11).?);
    try t.expect(registry.afterId(12) == null);
    try t.expect(registry.afterId(std.math.maxInt(u64)) == null);
    try t.expect(registry.byId(11) == null);
    try t.expect(registry.lookup(&renamed, abi.SOCK_STREAM, 41) == null);
    try t.expectEqual(&replacement, registry.byId(12).?);
    registry.remove(&replacement);
}

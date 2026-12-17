//! Capability `Rights` bitmask governing kernel handle operations.
//!
//! Rights are strictly monotonic: duplicating a handle can only attenuate
//! (intersect) its rights mask and can never amplify privileges.

/// 32-bit packed capability permission mask attached to every `HandleTable` entry.
pub const Rights = packed struct(u32) {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
    map: bool = false,
    duplicate: bool = false,
    transfer: bool = false,
    wait: bool = false,
    manage: bool = false,
    _reserved: u24 = 0,

    /// Empty permission set.
    pub const none: Rights = .{};

    /// Full capability permission set.
    pub const all: Rights = .{
        .read = true,
        .write = true,
        .execute = true,
        .map = true,
        .duplicate = true,
        .transfer = true,
        .wait = true,
        .manage = true,
    };

    /// Read-only permission set.
    pub const read_only: Rights = .{ .read = true };

    /// Standard permissions for a newly created `VmObject`.
    pub const default_vmo: Rights = .{
        .read = true,
        .write = true,
        .map = true,
        .duplicate = true,
        .transfer = true,
    };

    /// Standard permissions for a newly created `Channel` endpoint.
    pub const default_channel: Rights = .{
        .read = true,
        .write = true,
        .transfer = true,
        .wait = true,
    };

    /// Standard permissions for a `Thread` capability.
    pub const default_thread: Rights = .{
        .read = true,
        .duplicate = true,
        .transfer = true,
        .wait = true,
        .manage = true,
    };

    /// Returns true if `self` holds every bit set in `required`.
    pub inline fn contains(self: Rights, required: Rights) bool {
        const cur: u32 = @bitCast(self);
        const req: u32 = @bitCast(required);
        return (cur & req) == req;
    }

    /// Returns the intersection (`self & mask`), strictly attenuating capabilities.
    pub inline fn intersect(self: Rights, mask: Rights) Rights {
        const a: u32 = @bitCast(self);
        const b: u32 = @bitCast(mask);
        return @bitCast(a & b);
    }

    /// Returns the union (`self | other`) for building capability masks.
    pub inline fn unionWith(self: Rights, other: Rights) Rights {
        const a: u32 = @bitCast(self);
        const b: u32 = @bitCast(other);
        return @bitCast(a | b);
    }
};

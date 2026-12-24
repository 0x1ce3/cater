//! Layer 4 exec and spawn input. User pointers are read exactly once.
//! The syscall retains every copied string until the loader has returned,
//! including on partial failure. The original address space may be gone.

const std = @import("std");
const AddressSpace = @import("../memory/address_space.zig").AddressSpace;
const usercopy = @import("../memory/usercopy.zig");
const max_items = 32;

/// A bounded vector that owns its copied strings, including partial input.
pub const Vector = struct {
    entries: [max_items][]const u8 = undefined,
    count: usize = 0,

    /// Borrow only initialized entries for a synchronous load.
    pub fn items(self: *const Vector) []const []const u8 {
        return self.entries[0..self.count];
    }

    fn copy(self: *Vector, allocator: std.mem.Allocator, as: *AddressSpace, vec_va: u64) !void {
        if (vec_va == 0) return;
        var tmp: [256]u8 = undefined;
        // Fetch the terminator as well. Silently truncating an argument list can
        // change the meaning of a command even if the executable itself is valid.
        for (0..max_items + 1) |i| {
            const ptr_va = vec_va +| i * @sizeOf(u64);
            const str_va = try usercopy.readUserValue(u64, as, ptr_va);
            if (str_va == 0) break;
            if (i == max_items) return error.TooManyArguments;
            const s = usercopy.copyStringFromUser(as, str_va, &tmp) catch |err| switch (err) {
                error.NameTooLong => return error.TooManyArguments,
                else => return err,
            };
            self.entries[i] = try allocator.dupe(u8, s);
            self.count += 1;
        }
    }
};

/// One syscall's arguments and environment. Defer cleanup before copying.
pub const Arguments = struct {
    argv: Vector = .{},
    envp: Vector = .{},

    /// Copy from the current image without retaining any user pointer.
    pub fn copy(self: *Arguments, allocator: std.mem.Allocator, as: *AddressSpace, argv: u64, envp: u64) !void {
        try self.argv.copy(allocator, as, argv);
        try self.envp.copy(allocator, as, envp);
    }

    /// Release copied strings in the original allocator on every exit path.
    pub fn deinit(self: *Arguments, allocator: std.mem.Allocator) void {
        for (self.argv.items()) |s| allocator.free(s);
        for (self.envp.items()) |s| allocator.free(s);
        self.* = .{};
    }
};

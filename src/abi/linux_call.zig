//! Layer 0 conversion from Linux entry registers to Cater's common Linux
//! syscall arguments. Pure translation only, without dereferencing pointers.
//! Keep the original registers in the trap frame for signal restarts.

const std = @import("std");
const p = @import("posix.zig");
const X64 = std.os.linux.syscalls.X64;
const cwd: u64 = @bitCast(@as(i64, p.AT_FDCWD));

/// Operations with no direct equivalent in the common syscall table.
pub const Format = enum { common, poll, select, dup_same, access, time, set_thread_pointer, get_thread_pointer, invalid };

/// Canonical arguments consumed by both the operation and signal completion.
pub const Call = struct {
    nr: u64,
    args: [6]u64,
    format: Format = .common,
};

fn call(nr: u64, args: [6]u64) Call {
    return .{ .nr = nr, .args = args };
}

/// Convert only the legacy aliases belonging to this guest ABI.
pub fn decode(nr: u64, a: [6]u64) Call {
    if (@import("guest").arch != .x86_64) return call(nr, a);
    const format: Format = switch (nr) {
        @backingInt(X64.arch_prctl) => switch (a[0]) {
            0x1002 => .set_thread_pointer, // ARCH_SET_FS
            0x1003 => .get_thread_pointer, // ARCH_GET_FS
            else => .invalid,
        },
        @backingInt(X64.open) => return call(p.Sys.openat, .{ cwd, a[0], a[1], a[2], 0, 0 }),
        @backingInt(X64.creat) => return call(p.Sys.openat, .{ cwd, a[0], p.O_WRONLY | p.O_CREAT | p.O_TRUNC, a[1], 0, 0 }),
        @backingInt(X64.stat) => return call(p.Sys.fstatat, .{ cwd, a[0], a[1], 0, 0, 0 }),
        @backingInt(X64.lstat) => return call(p.Sys.fstatat, .{ cwd, a[0], a[1], p.AT_SYMLINK_NOFOLLOW, 0, 0 }),
        @backingInt(X64.chmod) => return call(p.Sys.fchmodat, .{ cwd, a[0], a[1], 0, 0, 0 }),
        @backingInt(X64.link) => return call(p.Sys.linkat, .{ cwd, a[0], cwd, a[1], 0, 0 }),
        @backingInt(X64.symlink) => return call(p.Sys.symlinkat, .{ a[0], cwd, a[1], 0, 0, 0 }),
        @backingInt(X64.mkdir) => return call(p.Sys.mkdirat, .{ cwd, a[0], a[1], 0, 0, 0 }),
        @backingInt(X64.rename) => return call(p.Sys.renameat2, .{ cwd, a[0], cwd, a[1], 0, 0 }),
        @backingInt(X64.unlink) => return call(p.Sys.unlinkat, .{ cwd, a[0], 0, 0, 0, 0 }),
        @backingInt(X64.rmdir) => return call(p.Sys.unlinkat, .{ cwd, a[0], p.AT_REMOVEDIR, 0, 0, 0 }),
        @backingInt(X64.readlink) => return call(p.Sys.readlinkat, .{ cwd, a[0], a[1], a[2], 0, 0 }),
        @backingInt(X64.access) => .access,
        @backingInt(X64.dup2) => if (a[0] == a[1]) .dup_same else return call(p.Sys.dup3, .{ a[0], a[1], 0, 0, 0, 0 }),
        @backingInt(X64.pipe) => return call(p.Sys.pipe2, .{ a[0], 0, 0, 0, 0, 0 }),
        @backingInt(X64.poll) => .poll,
        @backingInt(X64.select) => .select,
        @backingInt(X64.time) => .time,
        @backingInt(X64.epoll_wait) => return call(p.Sys.epoll_pwait, .{ a[0], a[1], a[2], a[3], 0, 0 }),
        @backingInt(X64.epoll_create) => if (@as(i32, @bitCast(@as(u32, @truncate(a[0])))) <= 0) .invalid else return call(p.Sys.epoll_create1, @splat(0)),
        @backingInt(X64.eventfd) => return call(p.Sys.eventfd2, .{ a[0], 0, 0, 0, 0, 0 }),
        @backingInt(X64.inotify_init) => return call(p.Sys.inotify_init1, @splat(0)),
        @backingInt(X64.signalfd) => return call(p.Sys.signalfd4, .{ a[0], a[1], a[2], 0, 0, 0 }),
        @backingInt(X64.getpgrp) => return call(p.Sys.getpgid, @splat(0)),
        @backingInt(X64.fork) => return call(p.Sys.clone, .{ p.SIGCHLD, 0, 0, 0, 0, 0 }),
        @backingInt(X64.vfork) => return call(p.Sys.clone, .{ p.Clone.vfork, 0, 0, 0, 0, 0 }),
        // The fourth and fifth arguments are child_tid and TLS on x86-64.
        @backingInt(X64.clone) => return call(p.Sys.clone, .{ a[0], a[1], a[2], a[4], a[3], 0 }),
        else => .common,
    };
    return .{ .nr = nr, .args = a, .format = format };
}

test "legacy number aliases and clone argument order belong to the selected target" {
    const t = std.testing;
    const args = [6]u64{ 10, 11, 12, 13, 14, 15 };
    try t.expectEqual(p.Sys.read, decode(p.Sys.read, args).nr);
    try t.expectEqualDeep(args, decode(p.Sys.write, args).args);
    if (@import("guest").arch == .x86_64) {
        try t.expectEqualDeep([6]u64{ 10, 11, 12, 14, 13, 0 }, decode(56, args).args);
        try t.expectEqualDeep(call(257, .{ cwd, 10, 11, 12, 0, 0 }), decode(2, args));
        try t.expectEqualDeep(call(56, .{ p.Clone.vfork, 0, 0, 0, 0, 0 }), decode(58, args));
        try t.expectEqual(Format.set_thread_pointer, decode(158, .{ 0x1002, 1, 0, 0, 0, 0 }).format);
        try t.expectEqual(Format.get_thread_pointer, decode(158, .{ 0x1003, 1, 0, 0, 0, 0 }).format);
        try t.expectEqual(Format.invalid, decode(158, args).format);
        try t.expectEqual(Format.invalid, decode(213, @splat(0)).format);
        try t.expectEqual(Format.dup_same, decode(33, @splat(0)).format);
    } else {
        try t.expectEqualDeep(call(56, args), decode(56, args));
        try t.expectEqualDeep(call(220, args), decode(220, args));
        try t.expectEqualDeep(call(158, args), decode(158, args));
    }
}

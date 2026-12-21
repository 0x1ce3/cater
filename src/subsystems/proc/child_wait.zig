//! Layer 3 child status selection and Linux wait record conversion.
//! Pure snapshots let the lifecycle lock cover selection and consumption
//! while user copies and final object releases happen after unlocking.

const std = @import("std");
const abi = @import("../../abi/posix.zig");

/// A group ID of zero is resolved once when entering a wait. The same
/// selector is also used by kill, which excludes the sender for broadcast.
pub const Selector = union(enum) {
    all,
    process: u32,
    group: u32,

    /// Decode a signed Linux PID without ever negating INT_MIN.
    pub fn signed(pid: i32) error{NoProcess}!Selector {
        return switch (pid) {
            std.math.minInt(i32) => error.NoProcess,
            -1 => .all,
            0 => .{ .group = 0 },
            else => if (pid > 0) .{ .process = @intCast(pid) } else .{ .group = @intCast(-pid) },
        };
    }

    /// Bind group zero to the caller at the start of the operation.
    pub fn resolve(self: Selector, pgid: u32) Selector {
        return if (self == .group and self.group == 0) .{ .group = pgid } else self;
    }

    /// Test a member under the process table lock.
    pub fn matches(self: Selector, pid: u32, pgid: u32) bool {
        return switch (self) {
            .all => true,
            .process => |id| id == pid,
            .group => |id| id == pgid,
        };
    }
};

/// The event classes and consumption policy shared by wait4 and waitid.
pub const Request = struct {
    selector: Selector,
    options: u32,

    const transitions = abi.WSTOPPED | abi.WCONTINUED | abi.WEXITED;

    /// A wait4 always includes exit status and consumes its result.
    pub fn wait4(pid: i32, options: u64) !Request {
        const allowed: u64 = abi.WNOHANG | abi.WSTOPPED | abi.WCONTINUED;
        if (options & ~allowed != 0) return error.InvalidArgument;
        return .{ .selector = try Selector.signed(pid), .options = @intCast(options | abi.WEXITED) };
    }

    /// A waitid selects one or more event classes explicitly.
    pub fn waitid(kind: u64, id: u64, options: u64) !Request {
        const allowed: u64 = transitions | abi.WNOHANG | abi.WNOWAIT;
        if (options & ~allowed != 0 or options & transitions == 0) return error.InvalidArgument;
        if (kind != abi.P_ALL and id > std.math.maxInt(i32)) return error.InvalidArgument;
        const selector: Selector = switch (kind) {
            abi.P_ALL => .all,
            abi.P_PID => if (id != 0) .{ .process = @intCast(id) } else return error.InvalidArgument,
            abi.P_PGID => .{ .group = @intCast(id) },
            else => return error.InvalidArgument,
        };
        return .{ .selector = selector, .options = @intCast(options) };
    }

    /// Pending stop and continue records are independent of final status.
    pub fn accepts(self: Request, status: i32) bool {
        return self.options & eventClass(status) != 0;
    }
};

fn eventClass(status: i32) u32 {
    return if (status == 0xffff) abi.WCONTINUED else if (status & 0xff == 0x7f) abi.WSTOPPED else abi.WEXITED;
}

/// A zero PID indicates WNOHANG with eligible but unchanged children.
pub const Result = struct {
    pid: u32 = 0,
    wstatus: i32 = 0,
    usage: @import("usage.zig").Usage = .{},

    /// Fill the defined fields of siginfo_t and clear the rest, including
    /// when no child changed state.
    pub fn info(self: Result) abi.SigInfo {
        if (self.pid == 0) return .{ .signo = 0 };
        const status = self.wstatus;
        const sig = status & 127;
        var record = abi.SigInfo{ .signo = abi.SIGCHLD, .sender = self.pid };
        switch (eventClass(status)) {
            abi.WCONTINUED => {
                record.code = abi.CLD_CONTINUED;
                record.value = abi.SIGCONT;
            },
            abi.WSTOPPED => {
                record.code = abi.CLD_STOPPED;
                record.value = @intCast((status >> 8) & 255);
            },
            else => {
                record.code = if (sig == 0) abi.CLD_EXITED else abi.CLD_KILLED;
                record.value = @intCast(if (sig == 0) (status >> 8) & 255 else sig);
            },
        }
        return record;
    }
};

test "signed process selectors distinguish group, caller group, all and exact PID" {
    const t = std.testing;
    try t.expect((try Selector.signed(-1)).matches(42, 9));
    try t.expect((try Selector.signed(-42)).matches(9, 42));
    try t.expect(!(try Selector.signed(-42)).matches(42, 9));
    try t.expect((try Selector.signed(42)).matches(42, 9));
    try t.expect(!(try Selector.signed(42)).matches(9, 42));
    const group = (try Selector.signed(0)).resolve(9).resolve(12);
    try t.expect(group.matches(42, 9) and !group.matches(9, 12));
    try t.expectError(error.NoProcess, Selector.signed(std.math.minInt(i32)));
}

test "waitid requires event classes and validates ID and options" {
    const t = std.testing;
    const req = try Request.waitid(abi.P_PGID, 0, abi.WSTOPPED | abi.WNOWAIT | abi.WNOHANG);
    try t.expect(req.accepts(0x137f) and !req.accepts(0xffff) and !req.accepts(19));
    try t.expect((try Request.waitid(abi.P_ALL, 123, abi.WCONTINUED)).accepts(0xffff));
    try t.expect((try Request.wait4(0, 0)).accepts(0));
    try t.expectError(error.InvalidArgument, Request.wait4(1, abi.WNOWAIT));
    try t.expectError(error.InvalidArgument, Request.wait4(0, abi.WEXITED));
    try t.expectError(error.InvalidArgument, Request.waitid(abi.P_ALL, 0, abi.WNOHANG));
    try t.expectError(error.InvalidArgument, Request.waitid(abi.P_PID, 0, abi.WEXITED));
    try t.expectError(error.InvalidArgument, Request.waitid(abi.P_PGID, 0xffff_ffff, abi.WEXITED));
    try t.expectError(error.InvalidArgument, Request.waitid(0xff, 1, abi.WEXITED));
}

test "Linux wait statuses map to zeroed child notification records" {
    const t = std.testing;
    const empty = (Result{}).info();
    try t.expectEqual(abi.SigInfo{ .signo = 0 }, empty);
    for ([_]i32{ 0xff00, 9, 0x137f, 0xffff }, [_]i32{ 1, 2, 5, 6 }, [_]u64{ 255, 9, 19, 18 }) |status, code, value| {
        const record = (Result{ .pid = 42, .wstatus = status }).info();
        try t.expectEqual(abi.SigInfo{ .signo = abi.SIGCHLD, .code = code, .sender = 42, .value = value }, record);
    }
}

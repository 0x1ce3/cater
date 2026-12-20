//! Layer 4 local socket control messages. Senders snapshot descriptor
//! references before entering the transport. Receive reservations remain
//! private until every user output, including a batch length, has succeeded.

const std = @import("std");
const mem = std.mem;
const abi = @import("../abi/posix.zig");
const local = @import("../subsystems/net/local.zig");
const FdTable = @import("../subsystems/proc/fd_table.zig").FdTable;
const FileObject = @import("../subsystems/vfs/file_object.zig").FileObject;
const Process = @import("../subsystems/proc/process.zig").Process;
const usercopy = @import("../mm/usercopy.zig");
const max_rights = local.max_rights;
const max_control = abi.cmsg.space([max_rights]u32) + abi.cmsg.space(abi.Ucred);

const Requests = struct {
    numbers: [max_rights]u32 = undefined,
    count: usize = 0,

    fn parse(self: *Requests, bytes: []const u8, actual: abi.Ucred) !void {
        var reader = abi.cmsg.Reader{ .remaining = bytes };
        while (try reader.next()) |item| {
            if (item.level != abi.SOL_SOCKET) return error.InvalidArgument;
            switch (item.kind) {
                abi.SCM_RIGHTS => {
                    const len = item.data.len / @sizeOf(u32);
                    if (len == 0 or len > max_rights - self.count or item.data.len % @sizeOf(u32) != 0)
                        return error.InvalidArgument;
                    @memcpy(mem.sliceAsBytes(self.numbers[self.count..][0..len]), item.data);
                    self.count += len;
                },
                abi.SCM_CREDENTIALS => {
                    const requested = try item.value(abi.Ucred);
                    if (!std.meta.eql(actual, requested)) return error.InvalidCredentials;
                },
                else => return error.InvalidArgument,
            }
        }
    }
};

/// Owned by the sender until the transport has retained the queued subset.
pub const Outgoing = struct {
    files: [max_rights]*FileObject = undefined,
    count: usize = 0,

    /// Validate the entire list and retain all file references atomically.
    pub noinline fn load(self: *Outgoing, proc: *Process, addr: u64, len: u64, actual: abi.Ucred) !void {
        if (len == 0) return;
        var storage: [1024]u8 = undefined;
        if (len > storage.len) return error.MessageTooLarge;
        try usercopy.copyFromUser(proc.address_space, storage[0..len], addr);
        var requests = Requests{};
        try requests.parse(storage[0..len], actual);
        try proc.fd_table.retainMany(requests.numbers[0..requests.count], self.files[0..requests.count]);
        self.count = requests.count;
    }

    /// Release the sender's temporary references on success or failure.
    pub fn release(self: *Outgoing) void {
        for (self.files[0..self.count]) |file| file.release();
        self.count = 0;
    }
};

fn rightsCapacity(space: usize) usize {
    return (space -| @sizeOf(abi.cmsg.Header)) / @sizeOf(u32);
}

/// A transaction borrows the files from the reserved transport message.
pub const Incoming = struct {
    numbers: [max_rights]u32 = undefined,
    files: []const *FileObject = &.{},
    storage: [max_control]u8 = undefined,

    /// Encode credentials first and reserve only whole descriptors that fit.
    pub fn prepare(self: *Incoming, table: *FdTable, delivery: local.Delivery, passcred: bool, capacity: usize) abi.cmsg.Writer {
        var out = abi.cmsg.Writer{ .bytes = self.storage[0..@min(self.storage.len, capacity)] };
        if (passcred) out.append(abi.SOL_SOCKET, abi.SCM_CREDENTIALS, mem.asBytes(&delivery.sender));
        if (delivery.files.len == 0 or out.truncated) return out;
        const fit = @min(delivery.files.len, rightsCapacity(out.bytes.len - out.used));
        const count = if (fit == 0) 0 else table.reserveMany(self.numbers[0..fit]);
        self.files = delivery.files[0..count];
        if (count != 0) out.append(abi.SOL_SOCKET, abi.SCM_RIGHTS, mem.sliceAsBytes(self.numbers[0..count]));
        if (count < delivery.files.len) out.truncated = true;
        return out;
    }

    /// Publish the whole group or make every reservation reusable.
    pub fn finish(self: *Incoming, table: *FdTable, commit: bool, cloexec: bool) void {
        table.finishMany(self.numbers[0..self.files.len], if (commit) self.files else null, cloexec);
        self.files = &.{};
    }
};

test "local controls accept unaligned rights with verified sender identity" {
    const t = std.testing;
    const sender = abi.Ucred{ .pid = 37 };
    const pair = [_]u32{ 4, 17 };
    var storage: [128]u8 = undefined;
    var writer = abi.cmsg.Writer{ .bytes = storage[1..] };
    writer.append(abi.SOL_SOCKET, abi.SCM_CREDENTIALS, mem.asBytes(&sender));
    writer.append(abi.SOL_SOCKET, abi.SCM_RIGHTS, mem.asBytes(&pair));
    writer.append(abi.SOL_SOCKET, abi.SCM_RIGHTS, mem.asBytes(&pair[0]));
    var requests = Requests{};
    const bytes = writer.bytes[0..writer.used];
    try requests.parse(bytes, sender);
    try t.expectEqualSlices(u32, &.{ 4, 17, 4 }, requests.numbers[0..requests.count]);
    try t.expectError(error.InvalidCredentials, requests.parse(bytes, .{ .pid = 1 }));
    try t.expectError(error.InvalidCredentials, requests.parse(bytes, .{ .pid = 37, .uid = 3 }));
    writer.append(abi.SOL_SOCKET, abi.SCM_RIGHTS, "bad");
    try t.expectError(error.InvalidArgument, requests.parse(writer.bytes[0..writer.used], sender));
}

test "local control bounds preserve complete descriptor numbers only" {
    const t = std.testing;
    for (0..max_control + 1) |cap| {
        const n = rightsCapacity(cap);
        if (n != 0) try t.expect(16 + n * 4 <= cap);
        try t.expect(16 + (n + 1) * 4 > cap);
    }
    var storage: [max_control]u8 = undefined;
    const excess: [max_rights + 1]u32 = @splat(0);
    var writer = abi.cmsg.Writer{ .bytes = &storage };
    writer.append(abi.SOL_SOCKET, abi.SCM_RIGHTS, mem.asBytes(&excess));
    var requests = Requests{};
    try t.expectError(error.InvalidArgument, requests.parse(storage[0..writer.used], .{ .pid = 1 }));
}

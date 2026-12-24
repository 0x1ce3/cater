//! Local socket helpers for freestanding applications. All buffers are
//! caller-owned. Successful receives pass ownership of the returned file
//! descriptors to the caller, including descriptors obtained by peeking.

const std = @import("std");
const p = @import("cater_abi").posix;
const api = @import("posix.zig");

/// Maximum number of descriptors in one message.
pub const max_files = 64;

/// Counted pathname, abstract or unnamed address shared with the Linux ABI.
pub const Address = p.LocalAddress;

/// Open an unbound local socket. Flags are part of the type.
pub fn socket(kind: u32) i64 {
    return api.socket(p.AF_UNIX, kind, 0);
}

/// Bind a local name. An unnamed address requests automatic allocation.
pub fn bind(fd: i32, name: *const Address) i64 {
    const wire = name.input();
    return api.syscall3(p.Sys.bind, @bitCast(@as(i64, fd)), @intFromPtr(wire.ptr), wire.len);
}

/// Connect to a listener or choose the default datagram destination.
pub fn connect(fd: i32, name: *const Address) i64 {
    const wire = name.input();
    return api.syscall3(p.Sys.connect, @bitCast(@as(i64, fd)), @intFromPtr(wire.ptr), wire.len);
}

/// Accept a stream or sequenced-packet connection with optional flags.
pub fn accept(fd: i32, peer: ?*Address, flags: u32) i64 {
    if (peer) |name| name.len = name.storage.len;
    return api.syscall4(p.Sys.accept4, @bitCast(@as(i64, fd)), if (peer) |name| @intFromPtr(&name.storage) else 0, if (peer) |name| @intFromPtr(&name.len) else 0, flags);
}

/// Read the local name or the name captured when selecting a peer.
pub fn address(fd: i32, remote: bool, name: *Address) i64 {
    name.len = name.storage.len;
    return api.syscall3(if (remote) p.Sys.getpeername else p.Sys.getsockname, @bitCast(@as(i64, fd)), @intFromPtr(&name.storage), @intFromPtr(&name.len));
}

/// Create a pair with a shared type and independent nonblocking flags.
pub fn pair(kind: u32, fds: *[2]i32) i64 {
    return api.socketpair(p.AF_UNIX, kind, 0, fds);
}

/// Enable or disable sender credentials on the receiving endpoint.
pub fn passCredentials(fd: i32, enabled: bool) i64 {
    const value: i32 = @intFromBool(enabled);
    return api.setsockopt(fd, p.SOL_SOCKET, p.SO_PASSCRED, std.mem.asBytes(&value));
}

/// Read the credentials fixed at connection time.
pub fn peerCredentials(fd: i32, result: *p.Ucred) i64 {
    var length: u32 = @sizeOf(p.Ucred);
    const rc = api.getsockopt(fd, p.SOL_SOCKET, p.SO_PEERCRED, std.mem.asBytes(result), &length);
    if (rc < 0) return rc;
    return if (length == @sizeOf(p.Ucred)) 0 else p.negErrno(.EIO);
}

/// Send one message. The descriptors remain valid in the sending process.
pub fn send(fd: i32, bytes: []const u8, descriptors: []const i32, flags: u32) i64 {
    return sendTo(fd, bytes, descriptors, flags, null);
}

/// Send data and optional file descriptors to a selected datagram peer.
/// Omit the name for a connected socket.
pub fn sendTo(fd: i32, bytes: []const u8, descriptors: []const i32, flags: u32, peer: ?*const Address) i64 {
    if (descriptors.len > max_files) return p.negErrno(.EINVAL);
    const vectors = [_]p.IoVec{p.IoVec.input(bytes)};
    var msg = p.MsgHdr.init(&vectors);
    if (peer) |name| {
        msg.msg_name = @intFromPtr(name.input().ptr);
        msg.msg_namelen = @intCast(name.input().len);
    }
    var storage: [p.cmsg.space([max_files]i32)]u8 = undefined;
    if (descriptors.len != 0) {
        var writer = p.cmsg.Writer{ .bytes = &storage };
        writer.append(p.SOL_SOCKET, p.SCM_RIGHTS, std.mem.sliceAsBytes(descriptors));
        msg.msg_control = @intFromPtr(&storage);
        msg.msg_controllen = writer.used;
    }
    return api.sendmsg(fd, &msg, flags);
}

/// Installed file descriptors and optional sender credentials from one receive.
pub const Received = struct {
    descriptors: [max_files]i32 = undefined,
    count: usize = 0,
    credentials: ?p.Ucred = null,
    source: ?Address = null,
    flags: u32 = 0,

    /// Close any descriptors the caller has not taken ownership of separately.
    pub fn close(self: *Received) void {
        for (self.descriptors[0..self.count]) |fd| _ = api.close(fd);
        self.count = 0;
    }

    fn parse(self: *Received, bytes: []const u8) !void {
        var reader = p.cmsg.Reader{ .remaining = bytes };
        while (try reader.next()) |record| {
            if (record.level != p.SOL_SOCKET) continue;
            switch (record.kind) {
                p.SCM_CREDENTIALS => self.credentials = try record.value(p.Ucred),
                p.SCM_RIGHTS => {
                    const count = record.data.len / @sizeOf(i32);
                    if (count > max_files - self.count or record.data.len % @sizeOf(i32) != 0) return error.InvalidArgument;
                    @memcpy(std.mem.sliceAsBytes(self.descriptors[self.count..][0..count]), record.data);
                    self.count += count;
                },
                else => {},
            }
        }
    }
};

/// Receive a payload and its descriptors. Close previous results before reuse.
/// Include MSG_CMSG_CLOEXEC to prevent inheritance by an executed program.
pub fn receive(fd: i32, bytes: []u8, result: *Received, flags: u32) i64 {
    var storage: [p.cmsg.space([max_files]i32) + p.cmsg.space(p.Ucred)]u8 = undefined;
    const vectors = [_]p.IoVec{p.IoVec.output(bytes)};
    var msg = p.MsgHdr.init(&vectors);
    var source = Address{};
    msg.msg_name = @intFromPtr(&source.storage);
    msg.msg_namelen = source.storage.len;
    msg.msg_control = @intFromPtr(&storage);
    msg.msg_controllen = storage.len;
    const count = api.recvmsg(fd, &msg, flags);
    if (count < 0) return count;
    result.* = .{ .flags = msg.msg_flags };
    if (msg.msg_namelen > source.storage.len or msg.msg_controllen > storage.len) return p.negErrno(.EIO);
    if (msg.msg_namelen != 0) {
        source.len = msg.msg_namelen;
        result.source = source;
    }
    result.parse(storage[0..msg.msg_controllen]) catch {
        result.close();
        return p.negErrno(.EIO);
    };
    return count;
}

//! Layer 4 scalar and vectored Linux I/O. A retained open description and
//! one snapshot of the caller's vector table cover each operation. Reserved
//! transport data stays available until all output copies have succeeded.

const std = @import("std");
const mem = std.mem;
const mm_usercopy = @import("../mm/usercopy.zig");
const posix = @import("../abi/posix.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
const Socket = @import("../subsystems/net/socket.zig").Socket;
const datagram = @import("../subsystems/net/udp.zig");
const datagram6 = @import("../subsystems/net/udp6.zig");
const ip_options = @import("../subsystems/net/ip_options.zig");
const common = @import("posix_common.zig");
const mapError = common.mapError;
const castFd = common.castFd;
const negErrno = posix.negErrno;
const vfs = @import("../subsystems/vfs/mod.zig");
const mm_as = @import("../mm/address_space.zig");
const mm_frame = @import("../mm/frame.zig");
const time = @import("../ke/time.zig");
const max_payload = @import("../abi/native.zig").udp_max_payload;
const sockets = @import("sockets.zig");
const nl = @import("../abi/netlink.zig");
const max_query = @import("../subsystems/net/rtnetlink.zig").max_request;
const events = @import("events.zig");
const pipe_io = @import("pipe_io.zig");
const local = @import("../subsystems/net/local.zig");
const controls_local = @import("local_controls.zig");
const readAddress = sockets.readAddress;

/// Issue a scalar, vectored or batched transfer.
pub noinline fn dispatch(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    if (file.vnode.kind == .fifo and (nr == posix.Sys.read or nr == posix.Sys.write))
        return pipe_io.transfer(proc, file, nr == posix.Sys.write, &.{.{ .iov_base = args[1], .iov_len = args[2] }}, null);
    if (events.hasRecords(file) and (nr == posix.Sys.read or nr == posix.Sys.write))
        return events.transfer(proc, file, nr == posix.Sys.write, &.{.{ .iov_base = args[1], .iov_len = args[2] }});
    return switch (nr) {
        posix.Sys.read => sysRead(proc, file, args[1], args[2], null),
        posix.Sys.pread64 => sysRead(proc, file, args[1], args[2], args[3]),
        posix.Sys.write => sysWrite(proc, file, args[1], args[2], null),
        posix.Sys.pwrite64 => sysWrite(proc, file, args[1], args[2], args[3]),
        posix.Sys.sendto, posix.Sys.recvfrom => sysSocketIo(proc, file, nr, args),
        else => sysVector(proc, file, nr, args),
    };
}

// Snapshot all vectors first. Publish payload, result fields and any batch
// length while the transport still owns the packet or reserved byte prefix.
const MessageDestination = struct {
    proc: *Process,
    vectors: []const posix.IoVec,
    address: u64 = 0,
    address_len: u64 = 0,
    message: u64 = 0,
    name_capacity: u32 = 0,
    control: u64 = 0,
    control_capacity: u64 = 0,
    options: ip_options.Options = .{},
    metadata: ?datagram.Metadata = null,
    metadata6: ?datagram6.Metadata = null,
    local_controls: ?posix.cmsg.Writer = null,
    passcred: bool = false,
    cloexec: bool = false,
    copied: usize = 0,
    batch: ?*Batch = null,
    full_length: bool = false,

    fn deliver(self: *MessageDestination, packet: *const datagram.Packet) !void {
        self.metadata = packet.metadata;
        const name = posix.SockAddrIn.init(packet.source.ip, packet.source.port);
        try self.publish(mem.asBytes(&name), packet.data[0..packet.len]);
    }

    fn deliver6(self: *MessageDestination, packet: *const datagram6.Packet) !void {
        self.metadata6 = packet.metadata;
        const name = packet.source.name();
        try self.publish(mem.asBytes(&name), packet.data[0..packet.len]);
    }

    noinline fn deliverLocal(self: *MessageDestination, delivery: local.Delivery) !void {
        const source = if (delivery.source.len > 2) delivery.source.bytes() else "";
        if (self.message == 0) return self.publish(source, delivery.bytes);
        var transaction = controls_local.Incoming{};
        self.local_controls = transaction.prepare(&self.proc.fd_table, delivery, self.passcred, self.control_capacity);
        defer self.local_controls = null;
        errdefer transaction.finish(&self.proc.fd_table, false, false);
        try self.publish(source, delivery.bytes);
        transaction.finish(&self.proc.fd_table, true, self.cloexec);
    }

    fn deliverRouting(self: *MessageDestination, bytes: []const u8) !void {
        const kernel: nl.Address = .{};
        try self.publish(mem.asBytes(&kernel), bytes);
    }

    fn deliverStream(self: *MessageDestination, bytes: []const u8) !void {
        try self.publish("", bytes);
    }

    fn publish(self: *MessageDestination, source: []const u8, bytes: []const u8) !void {
        const space = self.proc.image.space;
        for (self.vectors) |vec| {
            if (self.copied == bytes.len) break;
            const size = @min(bytes.len - self.copied, vec.iov_len);
            if (size == 0) continue;
            try mm_usercopy.copyToUser(space, vec.iov_base, bytes[self.copied..][0..size]);
            self.copied += size;
        }
        if (self.message == 0) {
            if (self.address != 0) try sockets.writeName(space, self.address, self.address_len, source);
        } else {
            const len: u32 = if (self.address != 0) @intCast(source.len) else 0;
            const size = @min(self.name_capacity, len);
            if (size != 0) try mm_usercopy.copyToUser(space, self.address, source[0..size]);
            try mm_usercopy.writeUserValue(u32, space, self.message + @offsetOf(posix.MsgHdr, "msg_namelen"), &len);
            var control_len: u64 = 0;
            var flags: u32 = if (self.copied < bytes.len) posix.MSG_TRUNC else 0;
            if (self.cloexec) flags |= posix.MSG_CMSG_CLOEXEC;
            if (self.local_controls) |controls| {
                if (controls.used != 0) try mm_usercopy.copyToUser(space, self.control, controls.bytes[0..controls.used]);
                if (controls.truncated) flags |= posix.MSG_CTRUNC;
                control_len = controls.used;
            } else if (self.metadata != null or self.metadata6 != null) {
                var bytes_out: [@max(ip_options.max_receive, ip_options.max_receive6)]u8 = undefined;
                const capacity = @min(bytes_out.len, self.control_capacity);
                const controls = if (self.metadata) |metadata|
                    self.options.receive(metadata, time.epochUs(), bytes_out[0..capacity])
                else
                    self.options.receive6(self.metadata6.?, time.epochUs(), bytes_out[0..capacity]);
                if (controls.used != 0) try mm_usercopy.copyToUser(space, self.control, bytes_out[0..controls.used]);
                if (controls.truncated) flags |= posix.MSG_CTRUNC;
                control_len = controls.used;
            }
            try mm_usercopy.writeUserValue(u64, space, self.message + @offsetOf(posix.MsgHdr, "msg_controllen"), &control_len);
            try mm_usercopy.writeUserValue(u32, space, self.message + @offsetOf(posix.MsgHdr, "msg_flags"), &flags);
            // Publish the byte count before the queue head is released.
            if (self.batch) |batch| {
                const n: u32 = @intCast(if (self.full_length) bytes.len else self.copied);
                try mm_usercopy.writeUserValue(u32, space, batch.result, &n);
                batch.received = true;
            }
        }
    }

    fn receive(self: *MessageDestination, socket: *Socket, flags: u64) i64 {
        const udp = socket.isDatagram();
        const endpoint = socket.localEndpoint();
        var supported: u64 = posix.MSG_PEEK | posix.MSG_DONTWAIT;
        if (udp or socket.routing() != null or (endpoint != null and endpoint.?.kind != posix.SOCK_STREAM)) supported |= posix.MSG_TRUNC;
        if (endpoint != null and self.message != 0) supported |= posix.MSG_CMSG_CLOEXEC;
        if (flags & ~supported != 0) return negErrno(.EOPNOTSUPP);
        var no_wait = socket.nonblocking.load(.monotonic) or flags & posix.MSG_DONTWAIT != 0;
        var wait = socket.receive_timeout.load(.monotonic);
        if (self.batch) |batch| {
            if (batch.deadline) |deadline| {
                const remaining = deadline -| time.uptimeUs();
                if (remaining == 0) no_wait = true;
                if (wait == 0 or remaining < wait) wait = remaining;
            }
        }
        if (socket.routing()) |ep| {
            self.full_length = flags & posix.MSG_TRUNC != 0;
            const n = ep.receive(flags & posix.MSG_PEEK != 0, no_wait, wait, self, deliverRouting) catch |err| return mapError(err);
            return @intCast(if (self.full_length) n else self.copied);
        }
        if (endpoint) |ep| {
            self.full_length = flags & posix.MSG_TRUNC != 0;
            self.cloexec = flags & posix.MSG_CMSG_CLOEXEC != 0;
            self.passcred = socket.pass_credentials.load(.monotonic);
            const n = ep.receive(vectorLength(self.vectors), flags & posix.MSG_PEEK != 0, no_wait, wait, self, deliverLocal) catch |err| return mapError(err);
            if (n == null) {
                if (self.batch == null) self.publish("", "") catch |err| return mapError(err);
                return 0;
            }
            return @intCast(if (self.full_length) n.? else self.copied);
        }
        if (!udp) {
            const capacity = vectorLength(self.vectors);
            const n = socket.receiveStream(capacity, wait, no_wait, flags & posix.MSG_PEEK != 0, self, deliverStream) catch |err| return mapError(err);
            // EOF and zero-length reads have no reserved data to deliver.
            if (n == 0) self.publish("", "") catch |err| return mapError(err);
            if (self.batch) |batch| batch.stop = n == 0;
            return @intCast(n);
        }
        if (self.message != 0) self.options = socket.ipOptions();
        self.full_length = flags & posix.MSG_TRUNC != 0;
        const peek = flags & posix.MSG_PEEK != 0;
        const size = (if (socket.asDatagram6()) |v6|
            v6.receive(peek, no_wait, wait, self, deliver6)
        else
            socket.asDatagram().?.receive(peek, no_wait, wait, self, deliver)) catch |err| return mapError(err);
        // A drained SHUT_RD socket has no packet to publish. Do not expose
        // stale header fields or count EOF as a zero-length batch member.
        if (self.metadata == null and self.metadata6 == null and self.batch == null)
            self.publish("", "") catch |err| return mapError(err);
        return @intCast(if (self.full_length) size else self.copied);
    }
};

fn vectorLength(vectors: []const posix.IoVec) usize {
    var length: usize = 0;
    for (vectors) |vec| length +|= vec.iov_len;
    return length;
}

const SendTarget = struct {
    address: u64 = 0,
    length: u64 = 0,
    control: u64 = 0,
    control_len: u64 = 0,
};

// A single transport operation can make short progress across vector
// boundaries. Never skip a short suffix to send the next batch element.
noinline fn sendMessage(proc: *Process, socket: *Socket, vectors: []const posix.IoVec, target: SendTarget, flags: u64, batch: ?*Batch) i64 {
    if (flags & ~@as(u64, posix.MSG_DONTWAIT | posix.MSG_NOSIGNAL) != 0) return negErrno(.EOPNOTSUPP);
    if (socket.asDatagram6() != null) return sendPacket(true, proc, socket, vectors, target, flags);
    if (socket.isDatagram()) return sendPacket(false, proc, socket, vectors, target, flags);
    const endpoint = socket.localEndpoint();
    if (endpoint == null and target.control_len != 0) return negErrno(.EOPNOTSUPP);
    if (endpoint) |ep| {
        if (ep.kind != posix.SOCK_STREAM and vectorLength(vectors) > local.max_payload) return negErrno(.EMSGSIZE);
    }
    const routing = socket.routing();
    if (routing != null and vectorLength(vectors) > max_query) return negErrno(.EMSGSIZE);
    if (target.address != 0 and target.length != 0 and routing == null and (endpoint == null or endpoint.?.kind != posix.SOCK_DGRAM)) return negErrno(.EISCONN);
    const payload = proc.ioBuffer() catch return negErrno(.ENOMEM);
    var used: usize = 0;
    for (vectors) |vec| {
        const n = @min(payload.len - used, vec.iov_len);
        if (n == 0) continue;
        mm_usercopy.copyFromUser(proc.image.space, payload[used..][0..n], vec.iov_base) catch |err| return mapError(err);
        used += n;
        if (used == payload.len) break;
    }
    const no_wait = socket.nonblocking.load(.monotonic) or flags & posix.MSG_DONTWAIT != 0;
    if (routing) |ep| {
        const name = if (target.address != 0 and target.length != 0)
            sockets.readRouting(proc, target.address, target.length) catch |err| return mapError(err)
        else
            nl.Address{};
        return @intCast(ep.send(proc.pid, name, payload[0..used]) catch |err| return mapError(err));
    }
    const count = if (endpoint) |ep|
        sendLocal(proc, socket, ep, target, payload[0..used], no_wait) catch |err| return mapError(err)
    else
        socket.sendStream(payload[0..used], no_wait) catch |err| return mapError(err);
    if (batch) |b| b.stop = count < vectorLength(vectors);
    return @intCast(count);
}

noinline fn sendLocal(proc: *Process, socket: *Socket, ep: *local.Endpoint, target: SendTarget, payload: []const u8, no_wait: bool) !usize {
    const sender = posix.Ucred{ .pid = @intCast(proc.pid) };
    var rights = controls_local.Outgoing{};
    try rights.load(proc, target.control, target.control_len, sender);
    defer rights.release();
    const peer = if (target.address == 0 or target.length == 0) null else try sockets.readLocal(proc, target.address, target.length, false);
    const cwd = if (peer != null and peer.?.pathName() != null) proc.retainCwd() else null;
    defer if (cwd) |dir| dir.release();
    return ep.send(payload, .{ .files = rights.files[0..rights.count], .ceiling = proc.fd_table.limit.current() }, sender, no_wait, socket.send_timeout.load(.monotonic), peer, cwd);
}

noinline fn sendPacket(comptime v6: bool, proc: *Process, socket: *Socket, vectors: []const posix.IoVec, target: SendTarget, flags: u64) i64 {
    const peer = if (target.address == 0) null else if (v6)
        sockets.readAddress6(proc, target.address, target.length, false) catch |err| return mapError(err)
    else
        readAddress(proc, target.address, target.length) catch |err| return mapError(err);
    var control: [ip_options.max_send]u8 = undefined;
    if (target.control_len > control.len) return negErrno(.EMSGSIZE);
    const bytes = control[0..target.control_len];
    if (bytes.len != 0) mm_usercopy.copyFromUser(proc.image.space, bytes, target.control) catch |err| return mapError(err);
    const defaults = socket.ipOptions();
    const options = (if (v6) defaults.transmit6(bytes) else defaults.transmit(bytes)) catch |err| return mapError(err);
    // A loopback send can wake its receiver synchronously. Keep the
    // datagram off the guarded stack throughout protocol dispatch.
    const payload = (proc.ioBuffer() catch return negErrno(.ENOMEM))[0..max_payload];
    var used: usize = 0;
    for (vectors) |vec| {
        if (vec.iov_len == 0) continue;
        if (vec.iov_len > payload.len - used) return negErrno(.EMSGSIZE);
        mm_usercopy.copyFromUser(proc.image.space, payload[used..][0..vec.iov_len], vec.iov_base) catch |err| return mapError(err);
        used += vec.iov_len;
    }
    const no_wait = socket.nonblocking.load(.monotonic) or flags & posix.MSG_DONTWAIT != 0;
    const d = if (v6) socket.asDatagram6().? else socket.asDatagram().?;
    d.send(peer, payload[0..used], options, no_wait) catch |err| return mapError(err);
    return @intCast(used);
}

noinline fn sysSocketIo(proc: *Process, file: *vfs.FileObject, nr: u64, args: [6]u64) i64 {
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    const vector = posix.IoVec{ .iov_base = args[1], .iov_len = args[2] };
    if (nr == posix.Sys.sendto) return sendMessage(proc, socket, &.{vector}, .{ .address = args[4], .length = args[5] }, args[3], null);
    var dest = MessageDestination{ .proc = proc, .vectors = &.{vector}, .address = args[4], .address_len = args[5] };
    return dest.receive(socket, args[3]);
}

noinline fn sysRead(proc: *Process, file: *vfs.FileObject, buf_va: u64, count: u64, offset: ?u64) i64 {
    if (offset) |start| {
        if (start > std.math.maxInt(i64)) return negErrno(.EINVAL);
        if (file.flags & posix.O_ACCMODE == posix.O_WRONLY) return negErrno(.EBADF);
        if (file.vnode.kind == .directory) return negErrno(.EISDIR);
        if (!file.vnode.hasByteOffsets()) return negErrno(.ESPIPE);
    }
    if (count == 0) return 0;
    // Probe the first byte before a potentially blocking device read.
    const check_end = std.math.add(u64, buf_va, count) catch return negErrno(.EFAULT);
    if (buf_va < mm_as.user_va_min or check_end > mm_as.user_va_max) return negErrno(.EFAULT);
    const first_pa = proc.image.space.pinUserPageForCopy(buf_va, true) orelse return negErrno(.EFAULT);
    _ = mm_frame.decRef(first_pa);

    if (Socket.fromFile(file)) |socket| {
        if (socket.isDatagram() or socket.localEndpoint() != null or socket.routing() != null) {
            var dest = MessageDestination{ .proc = proc, .vectors = &.{.{ .iov_base = buf_va, .iov_len = count }} };
            return dest.receive(socket, 0);
        }
        // A usercopy fault must leave the receive cursor unchanged.
        const dest = mm_usercopy.ReadDestination{ .space = proc.image.space, .address = buf_va };
        return @intCast(socket.readInto(count, dest, mm_usercopy.ReadDestination.deliver) catch |err| return mapError(err));
    }
    const chunk_len: usize = @intCast(@min(count, 4096));
    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    const n = (if (offset) |start| file.readAt(start, bounce[0..chunk_len]) else file.read(bounce[0..chunk_len])) catch |e| return mapError(e);
    defer if (file.vnode.kind == .char_dev) std.crypto.secureZero(u8, bounce[0..n]);
    if (n > 0) {
        mm_usercopy.copyToUser(proc.image.space, buf_va, bounce[0..n]) catch |e| return mapError(e);
    }
    return @intCast(n);
}

const WriteOptions = vfs.FileObject.WriteOptions;

// Collect a page before locking the cursor or finding EOF. A scatter list
// that fits one page commits as a single record, even across independent
// append descriptions. No user page is touched under a filesystem lock.
noinline fn writeFile(proc: *Process, file: *vfs.FileObject, vectors: []const posix.IoVec, options: WriteOptions) i64 {
    if (file.flags & posix.O_ACCMODE == posix.O_RDONLY) return negErrno(.EBADF);
    const limit = @min(vectorLength(vectors), 16 * 1024 * 1024);
    if (limit == 0) return 0;
    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    var index: usize = 0;
    var skip: usize = 0;
    var total: usize = 0;
    var part = options;
    part.ceiling = proc.limits.fsize.current();
    while (total < limit) {
        const capacity = @min(bounce.len, limit - total);
        var used: usize = 0;
        while (used < capacity) {
            const vec = vectors[index];
            const n = @min(capacity - used, vec.iov_len - skip);
            if (n > 0) {
                const address = std.math.add(u64, vec.iov_base, skip) catch break;
                mm_usercopy.copyFromUser(proc.image.space, bounce[used..][0..n], address) catch break;
                skip += n;
                used += n;
            }
            if (skip == vec.iov_len) {
                index += 1;
                skip = 0;
            }
        }
        if (used == 0) return if (total > 0) @intCast(total) else negErrno(.EFAULT);
        if (options.position) |offset| part.position = offset + total;
        const n = file.writeBounded(bounce[0..used], part) catch |err| {
            return if (total > 0) @intCast(total) else common.writeError(proc, err);
        };
        total += n;
        if (n < capacity) break;
    }
    return @intCast(total);
}

noinline fn sysWrite(proc: *Process, file: *vfs.FileObject, buf_va: u64, count: u64, offset: ?u64) i64 {
    if (offset) |start| {
        if (start > std.math.maxInt(i64)) return negErrno(.EINVAL);
        if (!file.vnode.hasByteOffsets()) return negErrno(.ESPIPE);
    }
    const vector = [_]posix.IoVec{.{ .iov_base = buf_va, .iov_len = count }};
    if (file.vnode.kind == .file) return writeFile(proc, file, &vector, .{ .position = offset });
    if (Socket.fromFile(file)) |socket| {
        if (socket.isDatagram() or socket.localEndpoint() != null or socket.routing() != null)
            return sendMessage(proc, socket, &vector, .{}, 0, null);
    }
    if (count == 0) return 0;
    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    var total: usize = 0;
    // A stream write which made progress must not sleep again waiting for
    // window credit. Each bounce can already span several TCP segments.
    const limit = @min(count, if (file.vnode.kind == .socket) bounce.len else 16 * 1024 * 1024);
    while (total < limit) {
        const chunk = @min(bounce.len, limit - total);
        mm_usercopy.copyFromUser(proc.image.space, bounce[0..chunk], buf_va + total) catch |e| {
            return if (total > 0) @intCast(total) else mapError(e);
        };
        const n = file.write(bounce[0..chunk]) catch |e| {
            return if (total > 0) @intCast(total) else mapError(e);
        };
        total += n;
        if (n < chunk) break;
    }
    return @intCast(total);
}

const Batch = struct {
    deadline: ?u64 = null,
    result: u64 = 0,
    received: bool = false,
    stop: bool = false,
};

// Retain one open description for the entire batch. A later failure reports
// the completed prefix and leaves the failing input available for retry.
noinline fn sysVector(proc: *Process, file: *vfs.FileObject, nr: u64, args: [6]u64) i64 {
    if (nr != posix.Sys.sendmmsg and nr != posix.Sys.recvmmsg) return vectorIo(proc, file, nr, args, null);
    _ = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    if (args[2] > 64) return negErrno(.EINVAL);
    const sending = nr == posix.Sys.sendmmsg;
    var batch: Batch = .{};
    if (!sending and args[4] != 0) {
        const ts = mm_usercopy.readUserValue(posix.Timespec, proc.image.space, args[4]) catch |err| return mapError(err);
        batch.deadline = time.uptimeUs() +| (ts.waitMicros() catch return negErrno(.EINVAL));
    }
    const wait_one = !sending and args[3] & posix.MSG_WAITFORONE != 0;
    var flags = if (wait_one) args[3] & ~@as(u64, posix.MSG_WAITFORONE) else args[3];
    for (0..args[2]) |index| {
        const done: i64 = @intCast(index);
        const addr = args[1] +| index * @sizeOf(posix.MMsgHdr);
        batch.result = addr +| @offsetOf(posix.MMsgHdr, "msg_len");
        batch.received = false;
        if (sending) {
            // Validate both pages of a possibly unaligned output before sending.
            for ([_]u64{ batch.result, batch.result +| 3 }) |va| {
                const pa = proc.image.space.pinUserPageForCopy(va, true) orelse return if (done > 0) done else negErrno(.EFAULT);
                _ = mm_frame.decRef(pa);
            }
        }
        const rc = vectorIo(proc, file, if (sending) posix.Sys.sendmsg else posix.Sys.recvmsg, .{ args[0], addr, flags, 0, 0, 0 }, &batch);
        if (rc < 0) return if (done != 0) done else rc;
        if (sending) {
            const len: u32 = @intCast(rc);
            mm_usercopy.writeUserValue(u32, proc.image.space, batch.result, &len) catch |err| return if (done > 0) done else mapError(err);
        } else if (!batch.received) return done;
        if (batch.stop) return done + 1;
        if (wait_one) flags |= posix.MSG_DONTWAIT;
    }
    return @intCast(args[2]);
}

// A single reusable vector array bounds kernel stack use for all batch sizes.
noinline fn vectorIo(proc: *Process, file: *vfs.FileObject, nr: u64, args: [6]u64, batch: ?*Batch) i64 {
    const socket = Socket.fromFile(file);
    const message = nr == posix.Sys.sendmsg or nr == posix.Sys.recvmsg;
    const writing = nr == posix.Sys.writev or nr == posix.Sys.sendmsg or nr == posix.Sys.pwritev or nr == posix.Sys.pwritev2;
    const v2 = nr == posix.Sys.preadv2 or nr == posix.Sys.pwritev2;
    var options = WriteOptions{};
    if (v2 or nr == posix.Sys.preadv or nr == posix.Sys.pwritev) {
        // The low offset argument is already a full machine word on
        // Linux 64-bit targets. Only the v2 calls accept -1 for the cursor.
        if (!v2 or args[3] != std.math.maxInt(u64)) {
            if (args[3] > std.math.maxInt(i64)) return negErrno(.EINVAL);
            if (!file.vnode.hasByteOffsets()) return negErrno(.ESPIPE);
            options.position = args[3];
        }
        const flags: u32 = if (v2) @truncate(args[5]) else 0;
        const allowed = posix.RWF_APPEND | posix.RWF_NOAPPEND;
        if (flags & ~allowed != 0 or (!writing and flags != 0)) return negErrno(.EOPNOTSUPP);
        if (flags == allowed) return negErrno(.EINVAL);
        if (flags != 0) {
            if (!file.vnode.hasByteOffsets()) return negErrno(.EOPNOTSUPP);
            options.append = flags == posix.RWF_APPEND;
        }
    }
    var msg = posix.MsgHdr{ .msg_iov = args[1], .msg_iovlen = args[2] };
    if (message) {
        if (socket == null) return negErrno(.ENOTSOCK);
        msg = mm_usercopy.readUserValue(posix.MsgHdr, proc.image.space, args[1]) catch |err| return mapError(err);
    }
    var table: [64]posix.IoVec = undefined;
    if (msg.msg_iovlen > table.len) return negErrno(if (message) .EMSGSIZE else .EINVAL);
    const vectors = table[0..msg.msg_iovlen];
    if (vectors.len != 0) {
        mm_usercopy.copyFromUser(proc.image.space, mem.sliceAsBytes(vectors), msg.msg_iov) catch |err| return mapError(err);
    } else if (!message) return 0;
    if (file.vnode.kind == .fifo) return pipe_io.transfer(proc, file, writing, vectors, null);
    if (events.hasRecords(file)) return events.transfer(proc, file, writing, vectors);
    if (socket != null) {
        const flags = if (message) args[2] else 0;
        if (writing) return sendMessage(proc, socket.?, vectors, .{
            .address = msg.msg_name,
            .length = msg.msg_namelen,
            .control = msg.msg_control,
            .control_len = msg.msg_controllen,
        }, flags, batch);
        var dest = MessageDestination{
            .proc = proc,
            .vectors = vectors,
            .address = msg.msg_name,
            .name_capacity = msg.msg_namelen,
            .control = msg.msg_control,
            .control_capacity = msg.msg_controllen,
            .batch = batch,
            .message = if (message) args[1] else 0,
        };
        return dest.receive(socket.?, flags);
    }
    if (writing and file.vnode.kind == .file) return writeFile(proc, file, vectors, options);
    var total: i64 = 0;
    for (vectors) |vec| {
        if (vec.iov_len == 0) continue;
        // Do not sleep on a second stream read after making progress.
        if (!writing and total > 0) {
            if (file.vnode.ops.poll) |ready| {
                if (ready(file.vnode, null) & posix.POLLIN == 0) break;
            }
        }
        var part = options;
        if (options.position) |start| part.position = start + @as(u64, @intCast(total));
        const n = if (writing) sysWrite(proc, file, vec.iov_base, vec.iov_len, null) else sysRead(proc, file, vec.iov_base, vec.iov_len, part.position);
        if (n < 0) return if (total > 0) total else n;
        total += n;
        if (@as(u64, @intCast(n)) < vec.iov_len) break;
    }
    return total;
}

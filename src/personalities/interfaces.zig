//! Layer 4 read-only Linux network device ioctls. A retained socket
//! authorizes a request. All returned data is a value snapshot and the
//! network mutex is released before touching user memory.

const std = @import("std");
const mem = std.mem;
const posix = @import("../abi/posix.zig");
const links = @import("../abi/net_link.zig");
const net = @import("../subsystems/net/mod.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
const mapError = @import("posix_common.zig").mapError;
const copy = @import("../mm/usercopy.zig");

/// Accept the read-only subset of netdevice(7) on a socket descriptor.
pub noinline fn ioctl(proc: *Process, cmd: u32, arg: u64) i64 {
    switch (cmd) {
        posix.SIOCGIFCONF => list(proc, arg) catch |err| return mapError(err),
        posix.SIOCGIFNAME, posix.SIOCGIFINDEX, posix.SIOCGIFADDR, posix.SIOCGIFNETMASK, posix.SIOCGIFBRDADDR, posix.SIOCGIFMTU, posix.SIOCGIFHWADDR, posix.SIOCGIFTXQLEN, posix.SIOCGIFFLAGS => query(proc, cmd, arg) catch |err| return mapError(err),
        else => return posix.negErrno(.ENOTTY),
    }
    return 0;
}

fn address(req: *links.Request, value: u32) void {
    const record = posix.SockAddrIn.init(value, 0);
    @memcpy(req.data[0..@sizeOf(posix.SockAddrIn)], mem.asBytes(&record));
}

fn put(req: *links.Request, comptime T: type, value: T) void {
    @memcpy(req.data[0..@sizeOf(T)], mem.asBytes(&value));
}

fn query(proc: *Process, cmd: u32, arg: u64) !void {
    const space = proc.image.space;
    const in = try copy.readUserValue(links.Request, space, arg);
    const index = if (cmd == posix.SIOCGIFNAME) mem.bytesToValue(u32, in.data[0..4]) else in.index() orelse return error.NoDevice;
    const info = try net.linkInfo(index);
    var out = links.Request.init(index) orelse return error.NoDevice;
    const local = info.config.info;
    switch (cmd) {
        posix.SIOCGIFNAME, posix.SIOCGIFINDEX => put(&out, u32, index),
        posix.SIOCGIFFLAGS => put(&out, u16, @intCast(info.flags)),
        posix.SIOCGIFMTU => put(&out, u32, info.mtu),
        // DMA submission is synchronous. No software queue holds frames.
        posix.SIOCGIFTXQLEN => put(&out, u32, 0),
        posix.SIOCGIFHWADDR => {
            put(&out, u16, if (index == links.loopback) 772 else 1);
            @memcpy(out.data[2..8], &local.mac);
        },
        posix.SIOCGIFADDR, posix.SIOCGIFNETMASK, posix.SIOCGIFBRDADDR => {
            if (local.address == 0) return error.AddressNotAvailable;
            const mask: u32 = if (local.prefix_len == 0) 0 else @as(u32, std.math.maxInt(u32)) << @as(u5, @intCast(32 - local.prefix_len));
            const broadcast = if (index == links.loopback) 0 else local.address | ~mask;
            address(&out, if (cmd == posix.SIOCGIFADDR) local.address else if (cmd == posix.SIOCGIFNETMASK) mask else broadcast);
        },
        else => unreachable,
    }
    try copy.writeUserValue(links.Request, space, arg, &out);
}

fn list(proc: *Process, arg: u64) !void {
    const space = proc.image.space;
    var request = try copy.readUserValue(links.List, space, arg);
    const limit = if (request.records == 0) std.math.maxInt(usize) else std.math.cast(usize, request.len) orelse return error.InvalidArgument;
    const addresses = try net.ipv4Addresses();
    var records: [links.capacity + 1]links.Request = undefined;
    var count: usize = 0;
    for (addresses, 1..) |ip, id| {
        if (ip == 0) continue;
        if (count == limit / @sizeOf(links.Request)) break;
        records[count] = links.Request.init(@intCast(id)).?;
        address(&records[count], ip);
        count += 1;
    }
    const bytes = mem.sliceAsBytes(records[0..count]);
    if (request.records != 0 and bytes.len != 0) try copy.copyToUser(space, request.records, bytes);
    request.len = @intCast(bytes.len);
    try copy.writeUserValue(links.List, space, arg, &request);
}

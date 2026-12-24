//! Userspace TCP transfer client. A single poll loop owns the sockets and
//! keeps input alive through short writes. Benchmark data is verified by offset.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const native = cater.abi.native;
const again = p.negErrno(.EAGAIN);
const timeout_ms = 10_000;

fn usage() u8 {
    cater.io.eprint("usage: tcp [-6] [-I interface] <host> <port> [file|-]\n       tcp [-6] [-I interface] --bench <host> <port> <bytes> [streams]\n", .{});
    return 2;
}

fn connect(device: u32, peer: *const cater.Endpoint) !i32 {
    const raw = api.socket(peer.family(), p.SOCK_STREAM | p.SOCK_CLOEXEC, 0);
    if (raw < 0) return error.SocketFailed;
    const fd: i32 = @intCast(raw);
    errdefer _ = api.close(fd);
    if (device != 0 and api.bindInterface(fd, device) < 0) return error.InterfaceUnavailable;
    const rc = peer.connect(fd);
    if (rc < 0) {
        cater.io.eprint("tcp: connect failed ({d})\n", .{rc});
        return error.ConnectFailed;
    }
    if (api.fcntl(fd, p.F_SETFL, p.O_NONBLOCK) < 0) return error.NonblockingFailed;
    return fd;
}

fn wait(events: []p.PollFd) !void {
    const count = api.poll(events, timeout_ms);
    if (count < 0) return error.PollFailed;
    if (count == 0) return error.IdleTimeout;
    for (events) |event| {
        if (event.revents & (p.POLLERR | p.POLLNVAL) != 0) return error.DescriptorError;
    }
}

fn finish(fd: i32) !void {
    if (api.shutdown(fd, p.SHUT_WR) < 0) return error.ShutdownFailed;
}

fn transfer(device: u32, peer: *const cater.Endpoint, path: ?[:0]const u8) !void {
    const input: i32 = if (path) |name| blk: {
        if (std.mem.eql(u8, name, "-")) break :blk 0;
        const rc = api.open(name.ptr, p.O_RDONLY | p.O_CLOEXEC, 0);
        if (rc < 0) return error.OpenFailed;
        break :blk @intCast(rc);
    } else -1;
    defer {
        if (input > 0) _ = api.close(input);
    }
    const fd = try connect(device, peer);
    defer _ = api.close(fd);
    var out: [4096]u8 = undefined;
    var in: [4096]u8 = undefined;
    var pending: []const u8 = &.{};
    var sending = input >= 0;
    var receiving = true;
    if (!sending) try finish(fd);
    while (sending or receiving) {
        var events = [_]p.PollFd{
            .{ .fd = if (sending and pending.len == 0) input else -1, .events = p.POLLIN },
            .{ .fd = fd, .events = if (receiving) p.POLLIN else 0 },
        };
        if (pending.len != 0) events[1].events |= p.POLLOUT;
        try wait(&events);
        if (events[0].revents & (p.POLLIN | p.POLLHUP) != 0) {
            const n = api.read(input, &out);
            if (n < 0) return error.InputFailed;
            if (n == 0) {
                sending = false;
                try finish(fd);
            } else pending = out[0..@intCast(n)];
        }
        if (events[1].revents & p.POLLOUT != 0) {
            const n = api.write(fd, pending);
            if (n > 0) pending = pending[@intCast(n)..] else if (n != again) return error.SendFailed;
        }
        if (receiving and events[1].revents & (p.POLLIN | p.POLLHUP) != 0) {
            const n = api.read(fd, &in);
            if (n == again) continue;
            if (n < 0) return error.ReceiveFailed;
            if (n == 0) receiving = false;
            var written: usize = 0;
            while (written < n) {
                const rc = api.write(1, in[written..@intCast(n)]);
                if (rc <= 0) return error.OutputFailed;
                written += @intCast(rc);
            }
        }
    }
}

fn nowUs() !u64 {
    var ts: p.Timespec = .{};
    if (api.clockGettime(p.CLOCK_MONOTONIC, &ts) < 0) return error.ClockFailed;
    return @intCast(ts.tv_sec * 1_000_000 + @divTrunc(ts.tv_nsec, 1000));
}

fn pattern(id: usize, offset: usize) u8 {
    if (offset < 4) return "CTCP"[offset];
    return @truncate((offset * 31 + id * 73) ^ (offset >> 8) ^ (offset >> 16));
}

const Flow = struct {
    fd: i32 = -1,
    local: u16 = 0,
    sent: usize = 0,
    received: usize = 0,
    done: bool = false,

    fn step(self: *Flow, id: usize, len: usize, events: u16, buf: []u8) !void {
        if (events & p.POLLOUT != 0) {
            const part = buf[0..@min(buf.len, len - self.sent)];
            for (part, self.sent..) |*byte, index| byte.* = pattern(id, index);
            const n = api.write(self.fd, part);
            if (n > 0) self.sent += @intCast(n) else if (n != again) return error.SendFailed;
            if (self.sent == len) try finish(self.fd);
        }
        if (events & (p.POLLIN | p.POLLHUP) == 0) return;
        const n = api.read(self.fd, buf);
        if (n == again) return;
        if (n < 0) return error.ReceiveFailed;
        if (n == 0) {
            if (self.received != len or self.sent != len) return error.ShortEcho;
            self.done = true;
            return;
        }
        if (self.received + @as(usize, @intCast(n)) > self.sent) return error.ExcessEcho;
        for (buf[0..@intCast(n)], self.received..) |byte, index| {
            if (byte != pattern(id, index)) {
                cater.io.eprint("tcp: stream {d} mismatch at byte {d}\n", .{ id, index });
                return error.CorruptEcho;
            }
        }
        self.received += @intCast(n);
    }
};

fn benchmark(device: u32, peer: *const cater.Endpoint, len: usize, count: usize) !void {
    var storage: [native.tcp_capacity]Flow = @splat(.{});
    const flows = storage[0..count];
    defer for (flows) |flow| {
        if (flow.fd >= 0) _ = api.close(flow.fd);
    };
    for (flows) |*flow| {
        flow.fd = try connect(device, peer);
        flow.local = try peer.localPort(flow.fd);
    }
    var events: [native.tcp_capacity]p.PollFd = undefined;
    var buf: [4096]u8 = undefined;
    const start = try nowUs();
    var active = count;
    while (active != 0) {
        for (flows, 0..) |flow, i| {
            events[i] = .{ .fd = if (flow.done) -1 else flow.fd, .events = p.POLLIN };
            if (flow.sent < len) events[i].events |= p.POLLOUT;
        }
        try wait(events[0..count]);
        for (flows, 0..) |*flow, i| {
            if (flow.done) continue;
            try flow.step(i, len, events[i].revents, &buf);
            if (flow.done) active -= 1;
        }
    }
    const elapsed = @max(1, (try nowUs()) -| start);
    const total = count * len;
    const totals = switch (peer.*) {
        .v4 => |ip| try statsFor(ip, flows),
        .v6 => |ip| try statsFor(ip, flows),
    };
    cater.io.print("tcp: {d} streams, {d} sent, {d} verified, {d} us, {d} KiB/s each way, peak={d} retransmits={d}\n", .{
        count, total, total, elapsed, total * 1_000_000 / elapsed / 1024, totals.peak, totals.retries,
    });
}

const Totals = struct { peak: u16 = 0, retries: u64 = 0 };

fn statsFor(peer: anytype, flows: []const Flow) !Totals {
    const v6 = @TypeOf(peer) == p.SockAddrIn6;
    const Row = if (v6) native.Tcp6Info else native.TcpStats;
    var stats: [if (v6) native.tcp6_capacity else native.tcp_capacity]Row = undefined;
    const n = if (v6) cater.native.tcp6Info(&stats) else cater.native.tcpStats(&stats);
    if (n < 0) return error.StatsFailed;
    var totals: Totals = .{};
    for (flows) |flow| {
        for (stats[0..@intCast(n)]) |stat| {
            if (v6) {
                if (stat.port != flow.local or stat.peer_port != peer.portValue() or
                    !stat.peer.eql(peer.sin6_addr)) continue;
            } else if (stat.endpoint.local_port != flow.local or stat.endpoint.remote_address != peer.addressValue() or
                stat.endpoint.remote_port != peer.portValue()) continue;
            totals.peak = @max(totals.peak, stat.peak_flight);
            totals.retries += stat.retransmits;
            break;
        } else return error.MissingFlow;
    }
    return totals;
}

/// Send a file or stdin, or time concurrent transfers against an echo server.
pub fn main(argv: []const [:0]const u8) u8 {
    const opts = cater.LinkOptions.parse(argv[1..]) orelse return usage();
    const v6 = opts.v6;
    const args = opts.args;
    const bench = args.len > 0 and std.mem.eql(u8, args[0], "--bench");
    const params = if (bench) args[1..] else args;
    if (if (bench) params.len < 3 or params.len > 4 else params.len < 2 or params.len > 3) return usage();
    const host = params[0];
    const port = std.fmt.parseInt(u16, params[1], 10) catch return usage();
    const len = if (bench) std.fmt.parseInt(u32, params[2], 10) catch return usage() else 0;
    const streams = if (params.len == 4) std.fmt.parseInt(u8, params[3], 10) catch return usage() else 1;
    if (port == 0 or (bench and len == 0) or streams == 0 or streams > native.tcp_capacity) return usage();
    const peer = cater.native.resolveEndpointOn(host, port, v6, opts.index) catch |err| {
        cater.io.eprint("tcp: {s}: {s}\n", .{ host, @errorName(err) });
        return 1;
    };
    const result = if (bench) benchmark(opts.index, &peer, len, streams) else transfer(opts.index, &peer, if (params.len == 3) params[2] else null);
    result catch |err| {
        cater.io.eprint("tcp: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

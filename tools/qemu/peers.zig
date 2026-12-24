//! Host network peers for QEMU. The runner owns sockets and joins workers before exit.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;

/// Choose test protocol handling or transparent echo.
pub const TcpMode = enum { fixture, echo };

/// Serve concurrent guest streams until the listener closes.
pub fn serveTcp(io: Io, server: *Io.net.Server, mode: TcpMode) void {
    var clients: Io.Group = .init;
    defer clients.cancel(io);
    while (true) {
        const stream = server.accept(io) catch |err| {
            if (err != error.Canceled) std.debug.print("TCP server accept: {s}\n", .{@errorName(err)});
            return;
        };
        // A blocked client must not prevent accept or a different reply.
        clients.concurrent(io, serveClient, .{ io, stream, mode }) catch |err| {
            stream.close(io);
            std.debug.print("TCP server worker: {s}\n", .{@errorName(err)});
            return;
        };
    }
}

fn serveClient(io: Io, stream: Io.net.Stream, mode: TcpMode) void {
    defer stream.close(io);
    const result = if (mode == .echo) echoTcp(io, stream, &.{}) else replyTcp(io, stream);
    result catch |err| {
        if (err != error.Canceled) std.debug.print("TCP server exchange: {s}\n", .{@errorName(err)});
    };
}

fn sendAll(io: Io, stream: Io.net.Stream, data: []const u8) !void {
    var scratch: [512]u8 = undefined;
    var writer = stream.writer(io, &scratch);
    try writer.interface.writeAll(data);
    try writer.interface.flush();
}

fn checkEcho(io: Io, stream: Io.net.Stream, expected: []const u8) !void {
    var buf: [1024]u8 = undefined;
    var count: usize = 0;
    while (true) {
        var parts = [_][]u8{&buf};
        const n = try stream.read(io, &parts);
        if (n == 0) break;
        if (count + n > expected.len or !mem.eql(u8, buf[0..n], expected[count..][0..n])) return error.BadEcho;
        count += n;
    }
    if (count != expected.len) return error.ShortEcho;
}

fn inboundClients(io: Io, app: bool) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
    const first = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer first.close(io);
    const second = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer second.close(io);
    var payload: [6145]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i * 37);
    const data: []const u8 = if (app) &payload else "first";
    try sendAll(io, first, data);
    try sendAll(io, second, "second");
    try second.shutdown(io, .send);
    // The server must service the second client before the first reaches EOF.
    if (app) try checkEcho(io, second, "second");
    try first.shutdown(io, .send);
    if (!app) try checkEcho(io, second, "second");
    try checkEcho(io, first, data);
}

// Keep the first peer idle through both later transfers. A server that
// blocks in accept, read or write cannot finish this exchange.
fn eventClients(io: Io) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
    const idle = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer idle.close(io);
    var payload: [8193]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i * 43);
    for ([_][]const u8{ &payload, "next" }) |bytes| {
        const active = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer active.close(io);
        try sendAll(io, active, bytes);
        try active.shutdown(io, .send);
        try checkEcho(io, active, bytes);
    }
    try sendAll(io, idle, "last");
    try idle.shutdown(io, .send);
    try checkEcho(io, idle, "last");
}

fn finishUpload(io: Io, stream: Io.net.Stream, data: []const u8) !void {
    try sendAll(io, stream, data);
    try stream.shutdown(io, .send);
}

// Withhold all reads from the large stream until two UDP peers and another
// TCP stream complete. The writer may still be stalled when draining begins.
fn mixedClients(io: Io) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
    const slow = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer slow.close(io);
    var payload: [131075]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i * 59 + i / 4096);
    try sendAll(io, slow, payload[0..16384]);
    var writer = try io.concurrent(finishUpload, .{ io, slow, payload[16384..] });
    defer _ = writer.cancel(io) catch {};
    const fast = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer fast.close(io);
    try finishUpload(io, fast, "quick\\x00peer");
    try testUdpService(io);
    try checkEcho(io, fast, "quick\\x00peer");
    try checkEcho(io, slow, &payload);
    try writer.await(io);
}

/// Echo guest datagrams until cancellation.
pub fn serveUdp(io: Io, socket: Io.net.Socket) void {
    var buf: [1472]u8 = undefined;
    while (true) {
        const msg = socket.receive(io, &buf) catch return;
        socket.send(io, &msg.from, msg.data) catch return;
    }
}

fn udpClient(io: Io, socket: Io.net.Socket, bytes: []const u8) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53537) };
    try socket.send(io, &address, bytes);
    var buf: [1472]u8 = undefined;
    const reply = try socket.receive(io, &buf);
    if (!mem.eql(u8, reply.data, bytes)) return error.BadEcho;
}

fn testUdpService(io: Io) !void {
    const local: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const first = try local.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer first.close(io);
    const second = try local.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer second.close(io);
    var packet: [1472]u8 = undefined;
    for (&packet, 0..) |*byte, i| byte.* = @truncate(i * 17);
    try udpClient(io, first, "first");
    try udpClient(io, second, &packet);
    try udpClient(io, first, "end\x00");
}

const dns_large = "\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05large\x04test\x00\x00\x01\x00\x01";
const dns_answer = "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc0\x00\x02\x11";

const dns_answer6 = "\xc0\x0c\x00\x1c\x00\x01\x00\x00\x00\x3c\x00\x10\x20\x01\x0d\xb8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x11";

fn dnsAnswer(question: []const u8, expected: []const u8) ?[]const u8 {
    if (question.len != expected.len) return null;
    const kind = question.len - 4;
    if (!mem.eql(u8, question[0..kind], expected[0..kind]) or !mem.eql(u8, question[kind + 2 ..], expected[kind + 2 ..])) return null;
    return switch (mem.readInt(u16, question[kind..][0..2], .big)) {
        1 => dns_answer,
        28 => dns_answer6,
        else => null,
    };
}

fn replyDnsTcp(io: Io, stream: Io.net.Stream, request: []const u8, answer: []const u8) !void {
    // Put a large NULL record before the address record so success requires
    // reading across TCP segments. Split the length field across writes.
    var buffer: [2 + 28 + 12 + 1600 + dns_answer6.len]u8 = @splat(0);
    const response = buffer[0 .. 1642 + answer.len];
    mem.writeInt(u16, response[0..2], @intCast(response.len - 2), .big);
    @memcpy(response[2..30], request);
    response[4] = 0x81;
    response[5] = 0x80;
    response[9] = 2;
    @memcpy(response[30..42], "\xc0\x0c\x00\x0a\x00\x01\x00\x00\x00\x3c\x06\x40");
    @memcpy(response[1642..], answer);
    try sendAll(io, stream, response[0..1]);
    try sendAll(io, stream, response[1..]);
    try stream.shutdown(io, .send);
}

fn echoTcp(io: Io, stream: Io.net.Stream, prefix: []const u8) !void {
    if (prefix.len != 0) try sendAll(io, stream, prefix);
    var buffer: [8192]u8 = undefined;
    while (true) {
        var parts = [_][]u8{&buffer};
        const n = try stream.read(io, &parts);
        if (n == 0) break;
        try sendAll(io, stream, buffer[0..n]);
    }
    try stream.shutdown(io, .send);
}

fn replyTcp(io: Io, stream: Io.net.Stream) !void {
    var request: [5013]u8 = undefined;
    var count: usize = 0;
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    while (count < request.len) {
        var parts = [_][]u8{request[count..]};
        const n = try stream.read(io, &parts);
        if (n == 0) break;
        count += n;
        // The first read can split the tag or contain a full block. Echo
        // every byte as it arrives, so streams can progress in both directions.
        if (count >= 4 and (mem.eql(u8, request[0..4], "CTCP") or mem.eql(u8, request[0..4], "\x00\x11\x22\x33"))) {
            return echoTcp(io, stream, request[0..count]);
        }
        if (count == 30 and mem.readInt(u16, request[0..2], .big) == 28) {
            if (dnsAnswer(request[4..count], dns_large)) |answer| return replyDnsTcp(io, stream, request[2..count], answer);
        }
        if (count == 4 and mem.eql(u8, request[0..4], "FILL")) {
            // Send more than one guest window while other clients run.
            const block: [1024]u8 = @splat(0x6b);
            for (0..16) |_| try writer.interface.writeAll(&block);
            try writer.interface.flush();
            try stream.shutdown(io, .send);
            if (try stream.read(io, &parts) != 0) return error.ExpectedEof;
            return;
        }
        if (count == 4 and mem.eql(u8, request[0..4], "NEXT")) {
            // This connection closes in the opposite order.
            try writer.interface.writeAll("done");
            try writer.interface.flush();
            try stream.shutdown(io, .send);
            if (try stream.read(io, &parts) != 0) return error.ExpectedEof;
            return;
        }
    }
    if (count == 5 and mem.eql(u8, request[0..4], "SLOT")) {
        try writer.interface.writeAll(request[4..5]);
        try writer.interface.flush();
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "DROPQ")) {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
        const queued = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer queued.close(io);
        try sendAll(io, queued, "unaccepted");
        var byte: [1]u8 = undefined;
        var parts = [_][]u8{&byte};
        const n = queued.read(io, &parts) catch |err| switch (err) {
            error.ConnectionResetByPeer => 0,
            else => return err,
        };
        if (n != 0) return error.ExpectedEof;
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    // The guest signals readiness over its existing outbound test channel.
    if (mem.eql(u8, request[0..count], "UDP-SERVER")) {
        try testUdpService(io);
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "MUX")) {
        try mixedClients(io);
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "POLL")) {
        try eventClients(io);
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "PAIR") or mem.eql(u8, request[0..count], "ECHO")) {
        try inboundClients(io, request[0] == 'E');
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "DROP")) {
        try stream.shutdown(io, .send);
        return;
    }
    if (count == 5012 and mem.eql(u8, request[0..8], "FORKEXEC")) {
        // A short writev must leave the trailing vector untouched.
        if (!mem.allEqual(u8, request[8..5008], 0x5a) or !mem.eql(u8, request[5008..5012], "DONE")) return error.BadPayload;
        try writer.interface.writeAll("shared stream");
        try writer.interface.flush();
        try stream.shutdown(io, .send);
        return;
    }
    // The peer must half-close first. Return two copies to exercise partial reads.
    if (count != 3001) return error.InvalidRequest;
    for (request[0..count], 0..) |byte, i| if (byte != i % 251) return error.BadPayload;
    try writer.interface.writeAll(request[0..count]);
    try writer.interface.writeAll(request[0..count]);
    try writer.interface.flush();
    try stream.shutdown(io, .send);
}

/// Answer deterministic DNS requests on the supplied socket.
pub fn serveDns(io: Io, socket: Io.net.Socket) void {
    const question = "\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05cater\x04test\x00\x00\x01\x00\x01";
    var buffer: [1472]u8 = undefined;
    while (true) {
        const msg = socket.receive(io, &buffer) catch |err| {
            if (err != error.Canceled) std.debug.print("DNS fixture receive: {s}\n", .{@errorName(err)});
            return;
        };
        // Exercise both ends of the unfragmented UDP size range.
        if (msg.data.len == 0 or (msg.data.len == buffer.len and mem.allEqual(u8, msg.data, 0x5a))) {
            socket.send(io, &msg.from, msg.data) catch return;
            continue;
        }
        if (msg.data.len == dns_large.len + 2 and dnsAnswer(msg.data[2..], dns_large) != null) {
            buffer[2] = 0x83;
            buffer[3] = 0x80;
            socket.send(io, &msg.from, msg.data) catch return;
            continue;
        }
        if (msg.data.len < 2) continue;
        const answer = dnsAnswer(msg.data[2..], question) orelse continue;
        buffer[2] = 0x81;
        buffer[3] = 0x80;
        buffer[7] = 1;
        @memcpy(buffer[msg.data.len..][0..answer.len], answer);
        socket.send(io, &msg.from, buffer[0 .. msg.data.len + answer.len]) catch return;
    }
}

//! Userspace DNS wire codec for A and AAAA host lookups. No allocation or shared
//! state. Only answers rooted at the original question can supply an address.
//! Compression jumps and alias traversal are bounded independently.

const std = @import("std");
const mem = std.mem;
const Address6 = @import("cater_abi").ipv6.Address;

fn recordCode(comptime T: type) u16 {
    return switch (T) {
        u32 => 1,
        Address6 => 28,
        else => @compileError("expected IPv4 or IPv6 DNS result"),
    };
}

fn get(bytes: []const u8) u16 {
    return mem.readInt(u16, bytes[0..2], .big);
}

/// Builds a recursive IN A question for one ASCII hostname.
pub fn query(name: []const u8, id: u16, buffer: *[512]u8) error{InvalidName}![]const u8 {
    return question(u32, name, id, buffer);
}

/// The record type is independent of the address family of the DNS server.
pub fn question(comptime T: type, name: []const u8, id: u16, buffer: *[512]u8) error{InvalidName}![]const u8 {
    const host = if (mem.endsWith(u8, name, ".")) name[0 .. name.len - 1] else name;
    if (host.len == 0 or host.len > 253) return error.InvalidName;
    @memset(buffer[0..12], 0);
    mem.writeInt(u16, buffer[0..2], id, .big);
    buffer[2] = 1;
    buffer[5] = 1;
    var off: usize = 12;
    var labels = mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return error.InvalidName;
        for (label) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return error.InvalidName;
        buffer[off] = @intCast(label.len);
        off += 1;
        @memcpy(buffer[off..][0..label.len], label);
        off += label.len;
    }
    buffer[off] = 0;
    mem.writeInt(u16, buffer[off + 1 ..][0..2], recordCode(T), .big);
    mem.writeInt(u16, buffer[off + 3 ..][0..2], 1, .big);
    return buffer[0 .. off + 5];
}

const Name = struct {
    bytes: [255]u8 = undefined,
    len: usize = 0,

    fn eql(a: *const Name, b: *const Name) bool {
        return std.ascii.eqlIgnoreCase(a.bytes[0..a.len], b.bytes[0..b.len]);
    }

    fn decode(msg: []const u8, offset: *usize) error{Malformed}!Name {
        var name: Name = .{};
        var pos = offset.*;
        var jumps: usize = 0;
        var limit = msg.len;
        while (pos < limit) {
            const n = msg[pos];
            if (n & 0xc0 == 0xc0) {
                if (limit - pos < 2 or jumps == 32) return error.Malformed;
                if (jumps == 0) offset.* = pos + 2;
                // Each pointer must reference an earlier, complete name.
                limit = pos;
                pos = get(msg[pos..]) & 0x3fff;
                if (pos < 12) return error.Malformed;
                jumps += 1;
                continue;
            }
            const size = @as(usize, n) + 1;
            if (n > 63 or size > limit - pos or size > name.bytes.len - name.len) return error.Malformed;
            @memcpy(name.bytes[name.len..][0..size], msg[pos..][0..size]);
            name.len += size;
            pos += size;
            if (n == 0) {
                if (jumps == 0) offset.* = pos;
                return name;
            }
        }
        return error.Malformed;
    }
};

/// Resolves a complete A answer, including an in-message CNAME chain.
/// Rejects mismatched questions, truncated replies and negative answers.
pub fn answer(request: []const u8, msg: []const u8) error{ Malformed, Truncated, NotFound, ServerFailure }!u32 {
    return resultFor(u32, request, msg);
}

/// Only a complete matching question can authorize an answer or TCP retry.
pub fn resultFor(comptime T: type, request: []const u8, msg: []const u8) error{ Malformed, Truncated, NotFound, ServerFailure }!T {
    if (request.len < 17 or msg.len < 12 or get(request) != get(msg) or
        msg[2] & 0xf8 != 0x80 or get(msg[4..]) != 1) return error.Malformed;
    var req_off: usize = 12;
    var expected = try Name.decode(request, &req_off);
    if (req_off + 4 != request.len or get(request[req_off..]) != recordCode(T) or get(request[req_off + 2 ..]) != 1)
        return error.Malformed;
    var start: usize = 12;
    const echoed = try Name.decode(msg, &start);
    if (!expected.eql(&echoed) or start + 4 > msg.len or
        !mem.eql(u8, msg[start..][0..4], request[req_off..])) return error.Malformed;
    // Only a matching question can cause the resolver to open a TCP socket.
    if (msg[2] & 2 != 0) return error.Truncated;
    switch (msg[3] & 15) {
        0 => {},
        3 => return error.NotFound,
        else => return error.ServerFailure,
    }
    start += 4;
    // Rescan the answer section so aliases may follow the address record.
    for (0..9) |_| {
        var off = start;
        var alias: ?Name = null;
        var result: ?T = null;
        for (0..get(msg[6..])) |_| {
            const owner = try Name.decode(msg, &off);
            if (off + 10 > msg.len) return error.Malformed;
            const kind = get(msg[off..]);
            const class = get(msg[off + 2 ..]);
            const len = get(msg[off + 8 ..]);
            off += 10;
            if (len > msg.len - off) return error.Malformed;
            if (class == 1 and owner.eql(&expected)) {
                if (kind == recordCode(T)) {
                    if (len != @sizeOf(T)) return error.Malformed;
                    if (result == null) result = if (T == u32) mem.readInt(u32, msg[off..][0..4], .big) else .{ .bytes = msg[off..][0..16].* };
                } else if (kind == 5) {
                    var end = off;
                    const next = try Name.decode(msg, &end);
                    if (alias) |previous| if (!next.eql(&previous)) return error.Malformed;
                    alias = next;
                    if (end != off + len) return error.Malformed;
                }
            }
            off += len;
        }
        if (result) |ip| return if (alias == null) ip else error.Malformed;
        expected = alias orelse return error.NotFound;
    }
    return error.Malformed;
}

test "DNS matches the question and follows a compressed CNAME to an A record" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    const req = try query("a.test.", 0xca7e, &buf);
    const wire = "\xca\x7e\x81\x80\x00\x01\x00\x02\x00\x00\x00\x00" ++
        "\x01A\x04test\x00\x00\x01\x00\x01" ++
        "\xc0\x0c\x00\x05\x00\x01\x00\x00\x00\x3c\x00\x04\x01b\xc0\x0e" ++
        "\xc0\x24\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc0\x00\x02\x07";
    var msg = wire.*;
    try t.expectEqual(0xc0000207, try answer(req, &msg));
    for (0..msg.len) |n| try t.expectError(error.Malformed, answer(req, msg[0..n]));
    msg[41] = 40;
    try t.expectError(error.Malformed, answer(req, &msg));
    msg[41] = 12;
    msg[25] = 14;
    try t.expectEqual(0xc0000207, try answer(req, &msg));
    msg[41] = 14;
    try t.expectError(error.NotFound, answer(req, &msg));
    msg[13] = 'c';
    try t.expectError(error.Malformed, answer(req, &msg));
    msg[2] |= 2;
    try t.expectError(error.Malformed, answer(req, &msg));
    msg[13] = 'a';
    try t.expectError(error.Truncated, answer(req, &msg));
    msg[0] ^= 1;
    try t.expectError(error.Malformed, answer(req, &msg));
}

test "DNS rejects invalid hostnames and handles negative replies" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    const long: [64]u8 = @splat('a');
    for ([_][]const u8{ "", ".", "x..", ".a", "a.-b", "a b", &long }) |bad| {
        try t.expectError(error.InvalidName, query(bad, 0, &buf));
    }
    const req = try query("cater.test", 1, &buf);
    var reply = buf;
    reply[2] = 0x81;
    reply[3] = 0x83;
    try t.expectError(error.NotFound, answer(req, reply[0..req.len]));
}

test "AAAA matches the original type, follows aliases and requires sixteen octets" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    const req = try question(Address6, "a.test.", 0xca7e, &buf);
    try t.expectEqual(28, get(req[req.len - 4 ..]));
    const packet = "\xca\x7e\x81\x80\x00\x01\x00\x02\x00\x00\x00\x00" ++
        "\x01a\x04test\x00\x00\x1c\x00\x01" ++
        "\xc0\x0c\x00\x05\x00\x01\x00\x00\x00\x3c\x00\x04\x01b\xc0\x0e" ++
        "\xc0\x24\x00\x1c\x00\x01\x00\x00\x00\x3c\x00\x10" ++
        "\x20\x01\x0d\xb8\xca\x7e\x00\x01\x00\x00\x00\x00\x00\x00\x01\x23";
    var msg = packet.*;
    const expected = Address6.fromWords(.{ 0x2001, 0xdb8, 0xca7e, 1, 0, 0, 0, 0x123 });
    try t.expect(expected.eql(try resultFor(Address6, req, &msg)));
    for (0..msg.len) |n| try t.expectError(error.Malformed, resultFor(Address6, req, msg[0..n]));
    try t.expectError(error.Malformed, answer(req, &msg));
    msg[51] = 15;
    try t.expectError(error.Malformed, resultFor(Address6, req, &msg));
    msg[51] = 16;
    msg[43] = 1;
    try t.expectError(error.NotFound, resultFor(Address6, req, &msg));
    msg[2] |= 2;
    try t.expectError(error.Truncated, resultFor(Address6, req, &msg));
    msg[21] = 1;
    try t.expectError(error.Malformed, resultFor(Address6, req, &msg));
}

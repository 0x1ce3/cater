//! Host-only Ethernet fixture shared by private QEMU link tests. A peer
//! owns both frame buffers and borrows incoming data for one receive only.
//! Packet construction is independent of the kernel protocol stack.
const std = @import("std");
const mem = std.mem;

/// Maximum untagged Ethernet frame without FCS.
pub const Frame = [1514]u8;
/// Link address passed to QEMU by the test launcher.
pub const guest_mac = "\x52\x54\x00\xca\x7e\x15";
/// Address of the host-side peer, local to the private link.
pub const server_mac = "\x02\x00\x00\x00\x00\x01";
/// Ethernet broadcast destination.
pub const broadcast = "\xff\xff\xff\xff\xff\xff";

/// Sum an even-length prefix or the final, possibly odd-length payload.
pub fn sum(bytes: []const u8) u32 {
    var value: u32 = 0;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2)
        value += mem.readInt(u16, bytes[i..][0..2], .big);
    if (i < bytes.len) value += @as(u16, bytes[i]) << 8;
    return value;
}

/// Complete a ones' complement checksum including any pseudo-header.
pub fn finish(value: u32) u16 {
    var result = value;
    while (result > 0xffff) result = (result >> 16) + (result & 0xffff);
    return ~@as(u16, @intCast(result));
}

/// Fill the header and clear all payload and padding bytes.
pub fn start(out: *Frame, dest: *const [6]u8, kind: u16, size: usize) []u8 {
    const frame = out[0..@max(size + 14, 60)];
    @memcpy(frame[0..6], dest);
    @memcpy(frame[6..12], server_mac);
    mem.writeInt(u16, frame[12..14], kind, .big);
    @memset(frame[14..], 0);
    return frame;
}

/// Receive Ethernet frames over loopback UDP. Associate a single QEMU
/// sender with the peer only after the first recognized protocol exchange.
pub fn serve(io: std.Io, socket: std.Io.net.Socket, peer: anytype) void {
    var remote: ?std.Io.net.IpAddress = null;
    var buffer: [2048]u8 = undefined;
    var out: Frame = undefined;
    while (true) {
        const msg = socket.receive(io, &buffer) catch return;
        const expected: std.Io.net.IpAddress = .{ .ip4 = .loopback(msg.from.getPort()) };
        if (!msg.from.eql(&expected)) continue;
        if (remote) |addr| if (!msg.from.eql(&addr)) continue;
        const input = msg.data;
        if (input.len < 14 or input.len > out.len or !mem.eql(u8, input[6..12], guest_mac)) continue;
        const reply = peer.receive(input, &out) catch |err| {
            std.debug.print("[link] {s} in {s} ({d} bytes)\n", .{ @errorName(err), @tagName(peer.phase), input.len });
            peer.failed = true;
            continue;
        } orelse continue;
        remote = msg.from;
        socket.send(io, &msg.from, reply) catch return;
    }
}

test "independent Internet checksum covers odd bytes and repeated carries" {
    try std.testing.expectEqual(0x220d, finish(sum("\x00\x01\xf2\x03\xf4\xf5\xf6\xf7")));
    try std.testing.expectEqual(0xfeff, finish(sum("\xff\xff\x01")));
    try std.testing.expectEqual(0xfffe, finish(0xffff0001));
}

//! Userspace SDK client for PID 1. Each exchange owns one connection.
//! Never accept a reply from a different controller or extend a caller's deadline.

const std = @import("std");
const api = @import("posix.zig");
const p = @import("cater_abi").posix;
const events = @import("events.zig");
const local = @import("local.zig");
const command = @import("command.zig");

/// Reserved normal exit of the console shell started with --init.
pub const poweroff_status = 100;
/// Abstract socket reserved by init before it forks the shell.
pub const endpoint = "cater.init";
/// Response bytes refer to the caller's buffer. Pending is only valid for wait.
pub const Reply = struct {
    status: enum(u8) { ok, rejected, pending },
    text: []const u8,
};

/// Submit one complete request to PID 1 and receive its bounded reply.
pub fn exchange(packet: []const u8, reply: []u8, deadline: events.Deadline) !Reply {
    const address = try local.Address.abstract(endpoint);
    const opened = local.socket(p.SOCK_SEQPACKET | p.SOCK_CLOEXEC | p.SOCK_NONBLOCK);
    if (opened < 0) return error.Socket;
    const fd: i32 = @intCast(opened);
    defer _ = api.close(fd);
    if (local.connect(fd, &address) != 0) return error.Unavailable;
    var peer: p.Ucred = undefined;
    if (local.peerCredentials(fd, &peer) != 0 or peer.pid != 1) return error.InvalidController;
    if (local.send(fd, packet, &.{}, p.MSG_NOSIGNAL) != packet.len) return error.Send;
    var poll = [_]p.PollFd{.{ .fd = fd, .events = p.POLLIN }};
    if (!try deadline.wait(&poll)) return error.Timeout;
    var received: local.Received = .{};
    defer received.close();
    const n = local.receive(fd, reply, &received, p.MSG_CMSG_CLOEXEC);
    if (n < 1 or received.count != 0 or received.flags & (p.MSG_TRUNC | p.MSG_CTRUNC) != 0) return error.InvalidReply;
    const status: @FieldType(Reply, "status") = switch (reply[0]) {
        0 => .ok,
        1 => .rejected,
        2 => .pending,
        else => return error.InvalidReply,
    };
    return .{ .status = status, .text = reply[1..@intCast(n)] };
}

/// Acknowledge startup after binding and opening resources. Standalone
/// programs have no CATER_NOTIFY entry and can use the same startup path.
pub fn ready(env: command.Environment) !void {
    const name = command.lookup(env, "CATER_NOTIFY") orelse return;
    var packet: [32]u8 = undefined;
    const message = try std.fmt.bufPrint(&packet, "ready\n{s}", .{name});
    var reply: [256]u8 = undefined;
    const result = try exchange(message, &reply, try events.Deadline.init(5 * std.time.ns_per_s));
    if (result.status != .ok) return error.ReadinessRejected;
}

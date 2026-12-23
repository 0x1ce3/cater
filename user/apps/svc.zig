//! Userspace client for the PID 1 service controller. One bounded request
//! and reply per sequenced-packet connection. Reject an unrelated peer.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const p = cater.abi.posix;
const local = cater.local;
const policy = @import("service_policy.zig");

const usage =
    \\usage: svc status [NAME] | start NAME | stop NAME | restart NAME
    \\       svc check FILE | apply FILE | reload
    \\  apply validates and replaces /data/services.conf. reload reads it.
    \\  Format: NAME auto|manual never|on-failure|always /path [args...]
    \\
;

fn request(packet: []const u8) !void {
    const address = try local.Address.abstract(policy.endpoint);
    const opened = local.socket(p.SOCK_SEQPACKET | p.SOCK_CLOEXEC | p.SOCK_NONBLOCK);
    if (opened < 0) return error.Socket;
    const fd: i32 = @intCast(opened);
    defer _ = api.close(fd);
    if (local.connect(fd, &address) != 0) return error.Unavailable;
    var peer: p.Ucred = undefined;
    if (local.peerCredentials(fd, &peer) != 0 or peer.pid != 1) return error.InvalidController;
    if (local.send(fd, packet, &.{}, p.MSG_NOSIGNAL) != packet.len) return error.Send;
    var poll = [_]p.PollFd{.{ .fd = fd, .events = p.POLLIN }};
    const deadline = try cater.events.Deadline.init(5 * std.time.ns_per_s);
    if (!try deadline.wait(&poll)) return error.Timeout;
    var reply: [policy.max_packet]u8 = undefined;
    const n = api.recv(fd, &reply, 0);
    if (n <= 1) return error.NoReply;
    const success = reply[0] == 0;
    try io.writeFully(if (success) 1 else 2, reply[1..@intCast(n)]);
    if (!success) return error.Rejected;
}

fn run(args: []const [:0]const u8) !void {
    if (args.len < 2 or args.len > 3) return error.Usage;
    const check = std.mem.eql(u8, args[1], "check");
    const action = if (check) .apply else std.meta.stringToEnum(policy.Action, args[1]) orelse return error.Usage;
    var data: [policy.max_file + 1]u8 = undefined;
    var arg: []const u8 = if (args.len == 3) args[2] else "";
    switch (action) {
        .apply => {
            if (args.len != 3) return error.Usage;
            arg = try @import("service_io.zig").read(args[2].ptr, &data);
            var staged: policy.Plan = .{};
            var line: usize = 0;
            staged.parse(arg, &line) catch |err| {
                io.eprint("svc: line {d}: {s}\n", .{ line, @errorName(err) });
                return error.Rejected;
            };
            if (check) {
                io.print("valid configuration: {d} services\n", .{staged.count});
                return;
            }
        },
        .reload => if (args.len != 2) return error.Usage,
        .status => if (args.len == 3 and arg.len == 0) return error.Usage,
        else => if (args.len != 3) return error.Usage,
    }
    var buf: [policy.max_packet]u8 = undefined;
    const packet = try std.fmt.bufPrint(&buf, "{s}\n{s}", .{ @tagName(action), arg });
    _ = policy.Request.parse(packet) catch return error.Usage;
    try request(packet);
}

/// An invalid command returns 2. The controller and I/O failures return 1.
pub fn main(args: []const [:0]const u8, _: cater.command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    run(args) catch |err| {
        if (err == error.Usage) {
            io.writeAll(2, usage);
            return 2;
        }
        if (err != error.Rejected) io.eprint("svc: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

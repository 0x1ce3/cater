//! Userspace client for the PID 1 service controller. One bounded request
//! and reply per sequenced-packet connection. Reject an unrelated peer.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const policy = @import("service_policy.zig");

const usage =
    \\usage: svc status [NAME] | start NAME | stop NAME | restart NAME
    \\       svc enable NAME | disable NAME | wait NAME | ready NAME
    \\       svc check FILE | apply FILE | reload
    \\  apply validates and replaces /data/services.conf. reload reads it.
    \\  Format: NAME auto|manual never|on-failure|always [notify] [requires=a,b] /path [args...]
    \\
;

fn request(packet: []const u8) !void {
    const deadline = try cater.events.Deadline.init(5 * std.time.ns_per_s);
    var reply: [policy.max_packet]u8 = undefined;
    while (true) {
        const result = try cater.service.exchange(packet, &reply, deadline);
        switch (result.status) {
            .ok => return io.writeFully(1, result.text),
            .rejected => {
                try io.writeFully(2, result.text);
                return error.Rejected;
            },
            .pending => _ = api.nanosleep(&.{ .tv_nsec = 50 * std.time.ns_per_ms }),
        }
    }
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

//! Userspace log sender. One line or argument list becomes a single
//! bounded record. No partial sends on oversized or malformed input.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const logs = cater.logs;
const p = cater.abi.posix;
const eq = std.mem.eql;
const usage =
    \\usage: logger [-s] [-k|-u socket] [-t tag] [-p [facility.]level] [--] [text ...]
    \\  -k  write to /dev/kmsg        -s  also print to stderr
    \\  Read one message per line from stdin when text is omitted.
    \\
;

const Plan = struct {
    path: ?[]const u8 = "/dev/log",
    pri: u16 = 13,
    tag: []const u8 = "logger",
    echo: bool = false,
    words: []const [:0]const u8 = &.{},

    fn parse(args: []const [:0]const u8) !Plan {
        var plan = Plan{};
        var explicit = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const opt = args[i];
            if (eq(u8, opt, "--")) {
                i += 1;
                break;
            }
            if (opt.len == 0 or opt[0] != '-') break;
            if (eq(u8, opt, "-s")) {
                plan.echo = true;
            } else if (eq(u8, opt, "-k")) {
                if (explicit) return error.Conflict;
                plan.path = null;
                explicit = true;
            } else {
                i += 1;
                if (i == args.len or args[i].len == 0) return error.MissingValue;
                if (eq(u8, opt, "-t")) {
                    plan.tag = args[i];
                } else if (eq(u8, opt, "-u")) {
                    if (explicit) return error.Conflict;
                    plan.path = args[i];
                    explicit = true;
                } else if (eq(u8, opt, "-p")) {
                    plan.pri = try logs.priority(args[i]);
                } else return error.InvalidOption;
            }
        }
        plan.words = args[i..];
        return plan;
    }

    fn send(self: *const Plan, sender: *const logs.Sender, bytes: []const u8) !void {
        try sender.send(self.pri, self.tag, bytes);
        if (self.echo) {
            try io.writeEscaped(2, self.tag);
            try io.writeFully(2, ": ");
            try io.writeEscaped(2, bytes);
            try io.writeFully(2, "\n");
        }
    }

    fn run(self: *const Plan) !void {
        var sender = try logs.Sender.init(self.path);
        defer sender.deinit();
        var line: [cater.abi.kmsg.text_limit]u8 = undefined;
        if (self.words.len != 0) {
            var out = std.Io.Writer.fixed(&line);
            for (self.words, 0..) |word, i| {
                if (i != 0) try out.writeByte(' ');
                try out.writeAll(word);
            }
            return self.send(&sender, out.buffered());
        }
        var input: [512]u8 = undefined;
        var used: usize = 0;
        while (true) {
            const rc = api.read(0, &input);
            if (rc == p.negErrno(.EINTR)) continue;
            if (rc < 0) return error.ReadFailed;
            if (rc == 0) break;
            for (input[0..@intCast(rc)]) |c| {
                if (c == '\n') {
                    try self.send(&sender, std.mem.trimEnd(u8, line[0..used], "\r"));
                    used = 0;
                } else {
                    if (used == line.len) return error.MessageTooLong;
                    line[used] = c;
                    used += 1;
                }
            }
        }
        if (used != 0) try self.send(&sender, line[0..used]);
    }
};

/// Submit records to the selected local destination.
pub fn main(args: []const [:0]const u8, _: cater.command.Environment) u8 {
    if (args.len == 2 and eq(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const plan = Plan.parse(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    plan.run() catch |err| {
        io.eprint("logger: {s}\n", .{if (err == error.WriteFailed) "message too long or output failed" else @errorName(err)});
        return 1;
    };
    return 0;
}

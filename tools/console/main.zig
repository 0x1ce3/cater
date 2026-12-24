//! Host serial console. A single thread owns the terminal and port until
//! disconnect. Opening a connection must never send input to the bootloader.

const std = @import("std");
const host = switch (@import("builtin").os.tag) {
    .linux => @import("linux.zig"),
    .windows => @import("windows.zig"),
    else => void,
};

const usage =
    \\Usage: cater-console PORT [BAUD]
    \\       zig build console -j1 -- COM8
    \\       zig build console -j1 -- /dev/ttyUSB0 115200
    \\Default: 115200 8N1, no flow control. Enter sends LF. Esc disconnects.
    \\
;

const Keyboard = struct {
    after_cr: bool = false,
    done: bool = false,

    // A pasted CRLF may straddle two reads. Each line must execute once.
    fn translate(self: *Keyboard, bytes: []u8) []const u8 {
        var n: usize = 0;
        for (bytes) |c| {
            if (c == 0x1b) {
                self.done = true;
                break;
            }
            const duplicate = self.after_cr and c == '\n';
            self.after_cr = c == '\r';
            if (duplicate) continue;
            bytes[n] = if (c == '\r') '\n' else c;
            n += 1;
        }
        return bytes[0..n];
    }
};

fn session(io: std.Io, port: anytype) !void {
    var keyboard: Keyboard = .{};
    var rx: [4096]u8 = undefined;
    var keys: [256]u8 = undefined;
    while (!keyboard.done) {
        const received, const typed = try port.poll(&rx, &keys);
        if (received != 0) try std.Io.File.stdout().writeStreamingAll(io, rx[0..received]);
        const bytes = keyboard.translate(keys[0..typed]);
        if (bytes.len != 0) try port.writeAll(bytes);
    }
}

fn connect(io: std.Io, path: [:0]const u8, baud: u32) !void {
    if (baud == 0) return error.InvalidBaud;
    if (host == void) return error.UnsupportedHost;
    var port = try host.open(path, baud);
    defer port.close();
    std.debug.print("Cater on {s}, {d} 8N1. Enter for a prompt, Esc to disconnect.\r\n", .{ path, baud });
    try session(io, &port);
}

test "reject zero baud before opening the terminal or port" {
    try std.testing.expectError(error.InvalidBaud, connect(std.testing.io, "", 0));
}

/// Open an explicit local device only after validating the command line.
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 1 or std.mem.eql(u8, args[1], "--help") or args.len > 3) {
        std.debug.print("{s}", .{usage});
        return if (args.len == 2) 0 else 2;
    }
    const baud = if (args.len == 3) std.fmt.parseInt(u32, args[2], 10) catch 0 else 115200;
    connect(init.io, args[1], baud) catch |err| {
        std.debug.print("cater-console: {s}: {s}\n", .{ args[1], @errorName(err) });
        return 1;
    };
    return 0;
}

test "serial connection is silent until input and never forwards the exit key" {
    const Fake = struct {
        polls: usize = 0,
        sent: std.Io.Writer.Allocating,

        fn poll(self: *@This(), _: []u8, keys: []u8) !struct { usize, usize } {
            const reads = [_][]const u8{ "", "ps\r", "\n\x03", "\r\n\x1bignored" };
            if (self.polls >= reads.len) return error.DidNotDisconnect;
            const bytes = reads[self.polls];
            self.polls += 1;
            @memcpy(keys[0..bytes.len], bytes);
            return .{ 0, bytes.len };
        }

        fn writeAll(self: *@This(), bytes: []const u8) !void {
            try std.testing.expect(self.polls > 1);
            try self.sent.writer.writeAll(bytes);
        }
    };
    var port = Fake{ .sent = .init(std.testing.allocator) };
    defer port.sent.deinit();
    try session(std.testing.io, &port);
    try std.testing.expectEqualStrings("ps\n\x03\n", port.sent.written());
}

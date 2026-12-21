//! Userspace terminal playback and offline validation. The transcript
//! and its classic timing file must stay unchanged during both passes.

const std = @import("std");
const cater = @import("cater");
const args_parser = @import("recording.zig");
const Transcript = @import("transcript.zig").Transcript;

const usage = "usage: scriptreplay [--check] [-m seconds] [-d divisor] timing [output [divisor]]\n" ++
    "The default output file is /tmp/typescript. Use -m0 for instant playback.\n" ++
    "Use --check to validate without printing terminal control sequences.\n";

/// Validate and replay an output-only recording using monotonic time.
pub fn main(args: []const [:0]const u8, _: cater.command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        cater.io.writeAll(1, usage);
        return 0;
    }
    const cfg = args_parser.replayArgs(args) catch {
        cater.io.writeAll(2, usage);
        return 2;
    };
    const summary = Transcript.play(cfg) catch |err| {
        cater.io.eprint("scriptreplay: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (cfg.check) {
        cater.io.print("chunks {d} bytes {d} duration {d}.{d:0>6}s\n", .{
            summary.frames, summary.bytes, summary.us / std.time.us_per_s, summary.us % std.time.us_per_s,
        });
    }
    return 0;
}

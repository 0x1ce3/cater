//! Userspace interrupt diagnostics. Read immutable route identifiers and
//! monotonic counters. A broken output stream stops repeat sampling.

const std = @import("std");
const cater = @import("cater");
const args = @import("monitor_args.zig");
const out = @import("monitor_output.zig");
const native = cater.abi.native;
const usage = "usage: irqstat [-i irq] [-d delay] [-n count]\n" ++
    "Display external IRQ claims, their target and devices. Delay accepts seconds or ms.\n";

fn report(options: args.IrqOptions) !void {
    var previous: [native.irq_capacity]u64 = @splat(0);
    for (0..options.count) |sample| {
        if (sample != 0) try out.pause(options.delay_ms);
        var found = false;
        var row: native.IrqInfo = undefined;
        var index: usize = 0;
        while (index < previous.len) : (index += 1) {
            const result = cater.native.irqInfo(index, &row);
            if (result == 0) break;
            if (result < 0) return error.ReadFailed;
            if (options.source) |id| if (id != row.source) continue;
            if (!found) {
                try out.print("Controller {s}  wires {d}  messages {d}\n", .{ row.kind.name(), row.wired_limit, row.message_limit });
                try out.print(" IRQ  CPU HART  CTX   PATH         CLAIMS      DELTA  DEVICES\n", .{});
                found = true;
            }
            var buf: [80]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try row.writeClients(&w);
            const delta = if (sample == 0) 0 else row.deliveries -| previous[index];
            try out.print("{d:>4} {d:>4} {d:>4} {d:>4} {s:>6} {d:>14} {d:>10}  {s}\n", .{
                row.source, row.cpu, row.hart, row.context, if (row.isMessage()) @as([]const u8, "MSI-X") else "wired", row.deliveries, delta, w.buffered(),
            });
            previous[index] = row.deliveries;
        }
        if (!found) {
            if (options.source != null) return error.NoSuchIrq;
            try out.print("No registered external interrupts\n", .{});
        }
    }
}

/// Print one sample by default, with optional line selection and repeats.
pub fn main(argv: []const [:0]const u8) u8 {
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "--help")) {
        cater.io.writeAll(1, usage);
        return 0;
    }
    const options = args.parseIrq(argv) catch {
        cater.io.writeAll(2, usage);
        return 2;
    };
    report(options) catch |err| {
        if (err == error.NoSuchIrq) {
            cater.io.writeAll(2, "irqstat: IRQ not found\n");
        } else cater.io.eprint("irqstat: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

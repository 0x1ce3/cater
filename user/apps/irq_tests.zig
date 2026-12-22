//! Userspace controller acceptance. Only the kernel consumes interrupts.
//! Compare monotonic samples by stable source and verify real delivery.

const std = @import("std");
const cater = @import("cater");
const native = cater.abi.native;
const sdk = cater.native;
const api = cater.posix;
const p = cater.abi.posix;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;
const Row = native.IrqInfo;

fn routes() void {
    var row: Row = undefined;
    assert(@sizeOf(Row) == 32, "irq: ABI size");
    assert(api.syscall2(native.Sys.irq_info, 0, 0) == p.negErrno(.EFAULT), "irq: missing buffer");
    assert(api.syscall2(native.Sys.irq_info, 0, @intFromPtr(support.ro_sentinel.ptr)) == p.negErrno(.EFAULT), "irq: read-only buffer");
    assert(sdk.irqInfo(std.math.maxInt(u64), &row) == 0, "irq: index overflow");
    var link: native.LinkInfo = .{};
    assert(sdk.linkInfo(1, &link) == 0, "irq: primary link");
    var random: [1]u8 = undefined;
    const rng = api.getrandom(&random, 0);
    assert(rng == 1 or rng == p.negErrno(.ENODEV), "irq: entropy status");
    const totals = cater.monitor.totals() catch unreachable;
    var seen: u8 = 0;
    var ids: [native.irq_capacity]u32 = undefined;
    var count: usize = 0;
    var first: Row = undefined;
    while (count < ids.len) : (count += 1) {
        const rc = sdk.irqInfo(count, &row);
        if (rc == 0) break;
        if (count == 0) first = row;
        assert(rc == 1 and row.kind == first.kind and row.context == first.context and row.hart == first.hart, "irq: controller identity");
        assert(row.cpu == first.cpu and row.cpu < totals.online and row.owners != 0, "irq: target");
        assert(row.source != 0 and row.source <= row.wired_limit, "irq: malformed source");
        assert((row.kind == .imsic and row.message_limit >= row.wired_limit) or
            (row.kind != .imsic and row.message_limit == 0), "irq: message identity span");
        assert(std.mem.indexOfScalar(u32, ids[0..count], row.source) == null, "irq: duplicate source");
        assert(row.owners & seen == 0 and row.deliveries > 0, "irq: duplicate device or no delivery");
        ids[count] = row.source;
        seen |= row.owners;
        if (row.networkCount() > 0) {
            assert(row.source == link.irq and row.networkCount() == 1, "irq: network source");
            assert(sdk.ping(link.config.info.gateway) >= 0, "irq: gateway probe");
        }
        var after: Row = undefined;
        assert(sdk.irqInfo(count, &after) == 1 and after.source == row.source and after.owners == row.owners, "irq: unstable route");
        assert(after.deliveries >= row.deliveries, "irq: count decreased");
        if (row.networkCount() > 0) assert(after.deliveries > row.deliveries, "irq: missing receive interrupt");
    }
    const optional = if (rng == 1) Row.entropy else @as(u8, 0);
    assert(count != 0 and sdk.irqInfo(count, &row) == 0, "irq: missing end");
    assert(seen == Row.serial | Row.ethernet | optional, "irq: active devices");
    cater.io.print("[UTEST] IRQ delivery {s} hart={d} context={d} nic={d} entropy={}\n", .{
        first.kind.name(), first.hart, first.context, link.irq, rng == 1,
    });
}

fn commands() void {
    var serial: Row = undefined;
    assert(sdk.irqInfo(0, &serial) == 1 and serial.owners & Row.serial != 0, "irq: serial route");
    var name: [12]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&name, "{d}", .{serial.source}, 0) catch unreachable;
    tool(&.{ "/bin/irqstat", "-i", text.ptr, "-d", "2ms", "-n", "2" }, 0, "uart");
    tool(&.{"/bin/irqstat"}, 0, "eth0");
    tool(&.{ "/bin/irqstat", "-n", "0" }, 2, "usage:");
    tool(&.{ "/bin/irqstat", "-i", "2047" }, 1, "IRQ not found");
    tool(&.{ "/bin/cat", "/proc/interrupts" }, 0, serial.kind.name());
    tool(&.{ "/bin/busybox", "cat", "/proc/interrupts" }, 0, "eth0");
}

/// Exercise actual interrupt paths and both installed readers.
pub fn run() void {
    routes();
    cater.io.writeAll(1, passed(213) ++ "Interrupt routes, shared ownership, monotonic counts and gateway delivery\n");
    commands();
    cater.io.writeAll(1, passed(214) ++ "Interrupt diagnostics, source filters, samples and procfs readers\n");
}

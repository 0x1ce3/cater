//! Userspace controller acceptance. Only the kernel consumes interrupts.
//! Compare monotonic samples by stable source and verify real delivery.

const std = @import("std");
const cater = @import("cater");
const native = cater.abi.native;
const sdk = cater.native;
const api = cater.posix;
const p = cater.abi.posix;
const support = @import("support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = @import("command.zig").tool;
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
        assert(row.source != 0 and (row.source <= row.wired_limit or row.isMessage()), "irq: malformed source");
        assert(switch (row.kind) {
            .imsic => row.message_limit >= row.wired_limit,
            .ioapic => row.wired_limit == 23 and row.message_limit == 37,
            .gicv3 => row.message_limit == 0 or row.message_limit >= 8192,
            .plic, .aplic => row.message_limit == 0,
        }, "irq: message identity span");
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
    tool(&.{ "/bin/irqstat", "-i", if (serial.kind == .ioapic) "37" else "2047" }, 1, "IRQ not found");
    tool(&.{ "/bin/cat", "/proc/interrupts" }, 0, serial.kind.name());
    tool(&.{ "/bin/busybox", "cat", "/proc/interrupts" }, 0, "eth0");
}

const Binding = native.PciInterrupt;

fn deviceIrq(source: u32) Row {
    var row: Row = undefined;
    for (0..native.irq_capacity) |i| {
        if (sdk.irqInfo(i, &row) != 1) break;
        if (row.source == source) return row;
    }
    assert(false, "pci: missing interrupt source");
    unreachable;
}

fn bindings() void {
    var irq: Binding = undefined;
    assert(@sizeOf(Binding) == 12 and sdk.pciInterrupt(std.math.maxInt(u64), &irq) == 0, "pci: interrupt ABI");
    assert(api.syscall2(native.Sys.pci_interrupt, 0, 0) == p.negErrno(.EFAULT), "pci: missing binding output");
    assert(api.syscall2(native.Sys.pci_interrupt, 0, @intFromPtr(support.ro_sentinel.ptr)) == p.negErrno(.EFAULT), "pci: read-only binding output");
    var msix: usize = 0;
    var intx: usize = 0;
    var polling: usize = 0;
    var wire: u32 = 0;
    var source: u32 = 0;
    var index: usize = 0;
    var entry: native.PciInfo = undefined;
    while (sdk.pciInfo(index, &entry) == 1) : (index += 1) {
        assert(sdk.pciInterrupt(index, &irq) == 1, "pci: interrupt index");
        var second: Binding = undefined;
        assert(sdk.pciInterrupt(index, &second) == 1 and std.meta.eql(second, irq), "pci: binding changed");
        if (irq.mode != .msix) assert(irq.vector == Binding.unmapped and irq.queue == Binding.unmapped, "pci: stray mapping");
        if (irq.mode != .intx) assert(irq.fallback == .none, "pci: unexpected fallback");
        // The boot and data disks both own queues. The host verifies
        // the exact count for its topology, including all-MMIO boots.
        const block = entry.vendor == 0x1af4 and entry.device == 0x1042;
        assert((irq.mode == .polling) == block, "pci: block polling binding");
        if (irq.mode == .unbound or irq.mode == .polling) {
            assert(irq.source == 0, "pci: unexpected source");
            if (block) polling += 1;
            continue;
        }
        const row = deviceIrq(irq.source);
        assert(entry.vendor == 0x1af4 and row.deliveries != 0, "pci: inactive source");
        if (entry.device == 0x1041) {
            wire = entry.irq;
            source = irq.source;
            assert(row.owners & Row.ethernet != 0, "pci: network interrupt");
        } else assert(entry.device == 0x1044 and row.owners & Row.entropy != 0, "pci: entropy interrupt");
        if (irq.mode == .msix) {
            assert(row.isMessage() and row.clients() == 1, "pci: dedicated device message");
            assert(irq.queue == 0 and irq.vector == 0 and irq.vectors > 0 and irq.vectors <= 2048, "pci: invalid vector mapping");
            assert(irq.source != entry.irq, "pci: wired identity collision");
            msix += 1;
        } else {
            assert(!row.isMessage() and entry.irq == irq.source, "pci: wired route");
            assert(irq.fallback == .unavailable or irq.fallback == .absent, "pci: unexpected mapping refusal");
            if (irq.fallback == .absent) assert(irq.vectors == 0, "pci: absent vector count");
            intx += 1;
        }
    }
    assert(index != 0 and sdk.pciInterrupt(index, &irq) == 0, "pci: interrupt end");
    cater.io.print("[UTEST] PCI interrupts msix={d} intx={d} polling={d} pin={d} nic={d}\n", .{ msix, intx, polling, wire, source });
}

fn readers() void {
    var index: usize = 0;
    var entry: native.PciInfo = undefined;
    var dedicated = false;
    while (sdk.pciInfo(index, &entry) == 1) : (index += 1) {
        var irq: Binding = undefined;
        assert(sdk.pciInterrupt(index, &irq) == 1, "pci: diagnostic binding");
        var out: [80]u8 = undefined;
        const marker: []const u8 = switch (irq.mode) {
            .unbound => continue,
            .polling => "Interrupts disabled (polling)",
            .intx => std.fmt.bufPrint(&out, "INTx IRQ {d} ({s})", .{ irq.source, irq.fallback.name() }) catch unreachable,
            .msix => std.fmt.bufPrint(&out, "MSI-X IRQ {d} queue 0 vector 0 of {d}", .{ irq.source, irq.vectors }) catch unreachable,
        };
        var name: [8]u8 = undefined;
        const address = std.fmt.bufPrintSentinel(&name, "{x:0>2}:{x:0>2}.{d}", .{ entry.bus, entry.slot, entry.function }, 0) catch unreachable;
        tool(&.{ "/bin/lspci", "-v", "-s", address.ptr }, 0, marker);
        if (irq.mode == .msix) {
            const source = std.fmt.bufPrintSentinel(&out, "{d}", .{irq.source}, 0) catch unreachable;
            tool(&.{ "/bin/irqstat", "-i", source.ptr }, 0, "MSI-X");
            dedicated = true;
        }
    }
    tool(&.{"/bin/irqstat"}, 0, if (dedicated) "MSI-X" else "wired");
    tool(&.{ "/bin/busybox", "cat", "/proc/interrupts" }, 0, if (dedicated) "MSI-X" else "uart");
}

/// Exercise actual interrupt paths and both installed readers.
pub fn run() void {
    routes();
    cater.io.writeAll(1, passed(213) ++ "Interrupt routes, shared ownership, monotonic counts and gateway delivery\n");
    commands();
    cater.io.writeAll(1, passed(214) ++ "Interrupt diagnostics, source filters, samples and procfs readers\n");
    bindings();
    cater.io.writeAll(1, passed(215) ++ "PCI interrupt bindings, dedicated MSI-X messages, INTx fallback and polling\n");
    readers();
    cater.io.writeAll(1, passed(216) ++ "PCI interrupt diagnostics, selected devices and queue vector reports\n");
}

//! Userspace PCI acceptance. The kernel owns discovery and configuration.
//! Tests use only immutable resource sizes, topology and ownership flags.

const std = @import("std");
const cater = @import("cater");
const native = cater.abi.native;
const p = cater.abi.posix;
const sdk = cater.native;
const support = @import("support.zig");
const passed = support.passed;
const assert = support.assert;
const tool = @import("command.zig").tool;
const Resources = native.PciResources;

fn inventory() void {
    var entry: native.PciInfo = undefined;
    var res: Resources = undefined;
    assert(@sizeOf(Resources) == 80, "pci: resource ABI");
    assert(cater.posix.syscall2(native.Sys.pci_resources, 0, 0) == p.negErrno(.EFAULT), "pci: null output");
    assert(sdk.pciResources(std.math.maxInt(u64), &res) == 0, "pci: resource limit");
    var count: u64 = 0;
    var bars: usize = 0;
    var assigned: usize = 0;
    var changed: usize = 0;
    var bridges: usize = 0;
    var display = false;
    while (count < 65536) : (count += 1) {
        const rc = sdk.pciInfo(count, &entry);
        if (rc == 0) break;
        assert(rc == 1 and sdk.pciResources(count, &res) == 1, "pci: inventory indexes");
        assert(res.flags & Resources.valid != 0 and res.pending == 0 and res._reserved == 0, "pci: resource status");
        var again: Resources = undefined;
        assert(sdk.pciResources(count, &again) == 1 and std.meta.eql(res, again), "pci: unstable snapshot");
        var present: u8 = 0;
        for (res.bars, 0..) |size, slot| {
            if (size == 0) continue;
            const bit = @as(u8, 1) << @intCast(slot);
            assert(size >= 16 and std.math.isPowerOfTwo(size), "pci: BAR length");
            if (entry.header_type == 1) assert(slot < 2, "pci: bridge slot");
            if (res.wide & bit != 0) {
                const limit: usize = if (entry.header_type == 1) 2 else 6;
                assert(slot + 1 < limit and res.bars[slot + 1] == 0, "pci: upper BAR used separately");
            }
            present |= bit;
            bars += 1;
        }
        assert((res.wide | res.prefetch | res.assigned) & ~present == 0, "pci: mask outside present slots");
        assigned += @popCount(res.assigned);
        if (entry.header_type == 1) {
            assert(res.secondary > entry.bus and res.subordinate >= res.secondary, "pci: downstream range");
            bridges += 1;
            for ([_]u64{ res.memory_window, res.prefetch_window }) |size|
                assert(size & 0xfffff == 0, "pci: bridge window alignment");
            if (res.flags & Resources.memory_changed != 0) {
                assert(res.memory_window >= 0x100000, "pci: memory forwarding");
                changed += 1;
            }
            if (res.flags & Resources.prefetch_changed != 0) {
                assert(res.prefetch_window >= 0x100000, "pci: prefetch forwarding");
                changed += 1;
            }
        } else {
            assert(res.memory_window == 0 and res.prefetch_window == 0 and res.secondary == 0 and res.subordinate == 0, "pci: endpoint forwarding");
        }
        if (entry.class_code == 3) {
            assert(res.bars[0] >= 4096 and res.assigned == 0, "pci: firmware display BAR moved");
            display = true;
        }
        if (entry.vendor == 0x1af4) {
            assert(res.bars[4] >= 16384 and res.wide & 0x10 != 0 and res.prefetch & 0x10 != 0, "pci: modern VirtIO region");
        }
    }
    assert(count < 65536 and sdk.pciResources(count, &res) == 0, "pci: snapshot end");
    assert(display and bars >= 2, "pci: missing display");
    cater.io.print("[UTEST] PCI resources assigned={d} windows={d} bridges={d} BARs={d}\n", .{ assigned, changed, bridges, bars });
}

fn commands() void {
    tool(&.{ "/bin/lspci", "-s", "00:00.0" }, 0, "Host bridge");
    tool(&.{ "/bin/lspci", "-s", "ff:1f.7" }, 1, "device not found");
    tool(&.{ "/bin/lspci", "-s", "00:20.0" }, 2, "usage:");
    tool(&.{ "/bin/lspci", "-s", "00:00.8" }, 2, "usage:");
    tool(&.{ "/bin/lspci", "-v", "-v" }, 2, "usage:");
    var i: u64 = 0;
    while (true) : (i += 1) {
        var entry: native.PciInfo = undefined;
        if (sdk.pciInfo(i, &entry) != 1) break;
        if (entry.class_code != 3 and entry.header_type != 1 and entry.vendor != 0x1af4) continue;
        var name: [8]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&name, "{x:0>2}:{x:0>2}.{d}", .{ entry.bus, entry.slot, entry.function }, 0) catch unreachable;
        var res: Resources = undefined;
        assert(sdk.pciResources(i, &res) == 1, "pci: command resource");
        const marker: []const u8 = if (entry.header_type == 1) "Buses " else if (entry.class_code == 3)
            "prefetchable firmware"
        else if (res.assigned & 0x10 != 0) "prefetchable kernel" else "prefetchable firmware";
        tool(&.{ "/bin/lspci", "-v", "-s", text.ptr }, 0, marker);
    }
}

fn topology() void {
    const absent = std.math.maxInt(u8);
    var parents: [256]u8 = @splat(absent);
    var limits: [256]u8 = @splat(0);
    var assigned: [256]bool = @splat(false);
    var paths: usize = 0;
    var changed: usize = 0;
    var retained: usize = 0;
    var depth: usize = 0;
    var previous: ?u16 = null;
    var index: u64 = 0;
    while (index < 65536) : (index += 1) {
        var entry: native.PciInfo = undefined;
        const rc = sdk.pciInfo(index, &entry);
        if (rc == 0) break;
        var res: Resources = undefined;
        assert(rc == 1 and sdk.pciResources(index, &res) == 1, "pci: topology inventory");
        const location = (@as(u16, entry.bus) << 8) | (@as(u16, entry.slot) << 3) | entry.function;
        if (previous) |before| assert(location > before, "pci: unordered or repeated function");
        previous = location;
        if (entry.bus != 0) assert(parents[entry.bus] != absent, "pci: detached function");
        const changed_bus = res.flags & Resources.bus_assigned != 0;
        if (entry.header_type != 1) {
            assert(!changed_bus, "pci: misplaced bus owner");
            if (entry.vendor == 0x1af4 and entry.device == 0x1041) {
                var bus = entry.bus;
                while (bus != 0) {
                    assert(parents[bus] < bus, "pci: cyclic IRQ route");
                    bus = parents[bus];
                    depth += 1;
                }
                assert(entry.irq != 0, "pci: NIC missing INTx route");
                paths += 1;
            }
            continue;
        }
        const first = res.secondary;
        const last = res.subordinate;
        assert(first > entry.bus and last >= first, "pci: reversed range");
        if (entry.bus != 0) assert(last <= limits[entry.bus], "pci: range outside parent");
        for (parents, 0..) |upstream, child| {
            if (upstream == entry.bus)
                assert(last < child or first > limits[child], "pci: overlapping siblings");
        }
        assert(parents[first] == absent, "pci: duplicate secondary bus");
        parents[first] = entry.bus;
        limits[first] = last;
        assigned[first] = changed_bus;
        if (changed_bus) changed += 1 else retained += 1;
        var name: [8]u8 = undefined;
        var label: [32]u8 = undefined;
        const address = std.fmt.bufPrintSentinel(&name, "{x:0>2}:{x:0>2}.{d}", .{ entry.bus, entry.slot, entry.function }, 0) catch unreachable;
        const source: []const u8 = if (changed_bus) "kernel" else "firmware";
        const expected = std.fmt.bufPrint(&label, "Buses {x:0>2}-{x:0>2} {s}", .{ first, last, source }) catch unreachable;
        tool(&.{ "/bin/lspci", "-s", address.ptr, "-v" }, 0, expected);
    }
    for (assigned, 0..) |owned, bus| {
        if (!owned) continue;
        var highest = bus;
        for (parents, 0..) |parent, child| {
            if (parent == bus and parent != absent) highest = @max(highest, limits[child]);
        }
        assert(limits[bus] == highest, "pci: temporary range retained");
    }
    cater.io.print("[UTEST] PCI paths assigned={d} retained={d} nics={d} depth={d}\n", .{ changed, retained, paths, depth });
}

/// Validate the two snapshots and the installed command on every boot.
pub fn run() void {
    inventory();
    cater.io.writeAll(1, passed(210) ++ "PCI memory inventory, assigned and retained BARs, paired registers and bridge windows\n");
    commands();
    cater.io.writeAll(1, passed(211) ++ "PCI command selection, verbose memory summaries and invalid selectors\n");
    topology();
    cater.io.writeAll(1, passed(212) ++ "PCI bus ownership, reserved ranges, route depth and bridge selection\n");
}

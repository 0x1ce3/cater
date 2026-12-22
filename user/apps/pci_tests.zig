//! Userspace PCI acceptance. The kernel owns discovery and configuration.
//! Tests use only immutable resource sizes, topology and ownership flags.

const std = @import("std");
const cater = @import("cater");
const native = cater.abi.native;
const p = cater.abi.posix;
const sdk = cater.native;
const support = @import("test_support.zig");
const passed = support.passed;
const assert = support.assert;
const tool = support.tool;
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

/// Validate the two snapshots and the installed command on every boot.
pub fn run() void {
    inventory();
    cater.io.writeAll(1, passed(210) ++ "PCI memory inventory, assigned and retained BARs, paired registers and bridge windows\n");
    commands();
    cater.io.writeAll(1, passed(211) ++ "PCI command selection, verbose memory summaries and invalid selectors\n");
}

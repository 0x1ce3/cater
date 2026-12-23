//! Layer 0 local xAPIC operations. The board driver supplies the mapped
//! register bank and calibrates the BSP before releasing any secondary.
//! Each CPU programs its own timer. NMI acknowledgements never take a lock.

const std = @import("std");
const VirtAddr = @import("../../mmu.zig").VirtAddr;
const Cpu = @import("mod.zig").Cpu;

/// Consume the single external source delivered by the current IDT gate.
pub const takeSource = Cpu.takeSource;

/// Private vectors above the external delivery range.
pub const timer = 0xf0;
/// Scheduler notification vector.
pub const ipi = 0xf1;
/// Local APIC spurious vector, which needs no EOI.
pub const spurious = 0xff;
/// External source IDs map to vectors by adding this offset.
pub const external_base = 0x30;

var registers: ?VirtAddr = null;
var lapic_hz: u64 = 0;
var tsc_hz: u64 = 0;
var ready = std.atomic.Value(u64).init(0);
var serial = std.atomic.Value(bool).init(false);
// One bit per physical APIC ID. Only the NMI stub clears remote bits.
export var pcTlbPending: u64 align(8) = 0;

fn write(offset: usize, value: u32) void {
    const ptr: *volatile u32 = registers.?.add(offset).toPtr(u32);
    ptr.* = value;
    _ = read(0x20);
}

fn read(offset: usize) u32 {
    const ptr: *const volatile u32 = registers.?.add(offset).toPtr(u32);
    return ptr.*;
}

/// Read this processor's 8-bit hardware destination.
pub fn id() u8 {
    return @truncate(read(0x20) >> 24);
}

/// Begin measuring the local timer against an independent board clock.
pub fn beginCalibration(base: VirtAddr) void {
    registers = base;
    configure();
    write(0x380, 0xffffffff);
}

/// Finish the BSP sample with the board reference rate and interval.
pub fn finishCalibration(hz: u64, ticks: u64, elapsed: u64) !void {
    const consumed = 0xffffffff - read(0x390);
    write(0x380, 0);
    if (ticks == 0 or consumed == 0 or elapsed == 0) return error.NoClock;
    lapic_hz = @intCast((@as(u128, consumed) * hz) / ticks);
    tsc_hz = @intCast((@as(u128, elapsed) * hz) / ticks);
    if (lapic_hz < 100 or tsc_hz < 100) return error.NoClock;
}

fn configure() void {
    write(0x80, 0);
    write(0xf0, 0x100 | spurious);
    write(0x350, 1 << 16);
    write(0x360, 1 << 16);
    write(0x320, (1 << 16) | timer);
    write(0x3e0, 3);
}

/// Join the set of CPUs that can cache shared kernel translations.
pub fn enable() void {
    configure();
    if (id() >= 64) @panic("APIC ID exceeds the shootdown bitmap");
    _ = ready.fetchOr(@as(u64, 1) << @intCast(id()), .acq_rel);
    write(0x320, timer);
}

/// Complete a local or external interrupt after its source is quiescent.
pub fn complete() void {
    write(0xb0, 0);
}

fn send(dest: u8, low: u32) void {
    const saved = Cpu.saveAndDisableIrq();
    defer Cpu.restoreIrq(saved);
    while (read(0x300) & 0x1000 != 0) Cpu.pause();
    write(0x310, @as(u32, dest) << 24);
    write(0x300, low | (1 << 14));
}

/// Queue a targeted scheduler request.
pub fn sendIpi(target: u64) void {
    send(@intCast(target), ipi);
}

/// Interrupts may be masked on a CPU waiting for the initiating VM lock.
/// NMI enters through an IST stack, reloads CR3 and clears one pending bit.
pub fn shootdown() void {
    if (@popCount(ready.load(.acquire)) < 2) return;
    const saved = Cpu.saveAndDisableIrq();
    defer Cpu.restoreIrq(saved);
    while (serial.cmpxchgWeak(false, true, .acquire, .monotonic) != null) Cpu.pause();
    defer serial.store(false, .release);
    var targets = ready.load(.acquire) & ~(@as(u64, 1) << @intCast(id()));
    @atomicStore(u64, &pcTlbPending, targets, .release);
    while (targets != 0) : (targets &= targets - 1) send(@intCast(@ctz(targets)), 4 << 8);
    while (@atomicLoad(u64, &pcTlbPending, .acquire) != 0) Cpu.pause();
}

/// Serialize timestamp reads relative to preceding loads.
pub inline fn counter() u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("lfence\n rdtsc"
        : [_] "={eax}" (low),
          [_] "={edx}" (high),
        :
        : .{ .memory = true });
    return (@as(u64, high) << 32) | low;
}

/// The BSP must calibrate the counter before the executive takes its epoch.
pub fn frequency() u64 {
    return tsc_hz;
}

/// Program a relative APIC one-shot for an absolute TSC deadline.
pub fn setNextEvent(deadline: u64) void {
    const delta = deadline -| counter();
    const ticks = (@as(u128, delta) * lapic_hz) / tsc_hz;
    write(0x380, @intCast(std.math.clamp(ticks, 1, 0xffffffff)));
}

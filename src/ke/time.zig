//! Monotonic kernel clock and periodic timer tick orchestration.
//!
//! Architecture-independent timekeeping layer built strictly atop `hal.Time`.
//! Calibrated at boot from the platform FDT `timebase-frequency` and driven at
//! `tick_hz` (100 Hz) on every online CPU.

const std = @import("std");
const hal = @import("../hal/hal.zig");

/// Periodic preemption tick frequency in Hz (10 ms quantum base).
pub const tick_hz: u64 = 100;

var timebase_hz: u64 = 10_000_000;
var ticks_per_jiffy: u64 = 100_000;
var boot_counter: u64 = 0;
var total_timer_irqs: std.atomic.Value(u64) = .init(0);

/// Optional scheduler tick callback registered in Milestone 5.
pub const SchedulerTickFn = *const fn () void;
var sched_tick_hook: ?SchedulerTickFn = null;

/// Calibrates monotonic timekeeping using the discovered counter frequency in Hz.
pub fn init(frequency_hz: u64) void {
    timebase_hz = if (frequency_hz > 0) frequency_hz else 10_000_000;
    ticks_per_jiffy = @max(timebase_hz / tick_hz, 1);
    boot_counter = hal.Time.readCounter();
}

/// Registers the Layer 1 scheduler tick callback invoked on each timer interrupt.
pub fn setSchedulerTickHook(hook: SchedulerTickFn) void {
    sched_tick_hook = hook;
}

/// Returns the calibrated counter frequency in Hz.
pub fn frequencyHz() u64 {
    return timebase_hz;
}

/// Returns monotonic elapsed microseconds since `time.init()`.
pub fn uptimeUs() u64 {
    const now = hal.Time.readCounter();
    const delta = now -| boot_counter;
    return @intCast((@as(u128, delta) * 1_000_000) / timebase_hz);
}

/// Returns monotonic elapsed milliseconds since `time.init()`.
pub fn uptimeMs() u64 {
    return uptimeUs() / 1000;
}

/// Returns total timer interrupts serviced across all CPUs.
pub fn totalTicks() u64 {
    return total_timer_irqs.load(.acquire);
}

/// Arms the next periodic timer interrupt on the calling CPU.
pub fn armNextTick() void {
    const next = hal.Time.readCounter() + ticks_per_jiffy;
    hal.Time.setNextEvent(next);
}

/// Busy-waits for `ms` milliseconds using the hardware counter (intended for early boot tests).
pub fn busyWaitMs(ms: u64) void {
    const target = hal.Time.readCounter() + (timebase_hz * ms) / 1000;
    while (hal.Time.readCounter() < target) {
        hal.Cpu.pause();
    }
}

/// Upward trap callback invoked on every per-CPU timer interrupt.
pub fn onTimerIrq() void {
    _ = total_timer_irqs.fetchAdd(1, .monotonic);
    armNextTick();
    if (sched_tick_hook) |cb| cb();
}

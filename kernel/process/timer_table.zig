//! Layer 3 timer slot storage. The process lifecycle lock protects every
//! transition. The tick fast path samples only the atomic owner count.

const std = @import("std");
const abi = @import("cater_abi").posix;
const Timer = @import("../core/deadline.zig").Timer;
const Clock = abi.usage.CpuClock;
const Event = @import("signals.zig").Event;
/// Maximum live POSIX timers per process.
pub const capacity = 16;

// Only transitions under the lifecycle lock change this count. The tick
// fast path avoids taking that lock while nobody needs notifications.
var active_owners: std.atomic.Value(u32) = .init(0);

/// Signal destination carried by a timer slot.
pub const Target = struct {
    sig: u32 = 0,
    tid: u32 = 0,
    value: u64 = 0,

    /// Validate signal number and delivery target.
    pub fn init(event: abi.SigEvent) !Target {
        if (event.notify == abi.SIGEV_NONE) return .{};
        if (event.notify != abi.SIGEV_SIGNAL and event.notify != abi.SIGEV_THREAD_ID) return error.InvalidArgument;
        if (event.signo < 1 or event.signo > abi.SIGRTMAX) return error.InvalidArgument;
        const directed = event.notify == abi.SIGEV_THREAD_ID;
        if (directed and event.tid <= 0) return error.InvalidArgument;
        return .{
            .sig = @intCast(event.signo),
            .tid = if (directed) @intCast(event.tid) else 0,
            .value = event.value,
        };
    }
};

/// Reservation and programmed schedule for one timer.
pub const Slot = struct {
    id: u32 = 0,
    creating: bool = false,
    clock: ?Clock = null,
    realtime: bool = false,
    target: Target = .{},
    schedule: Timer = .{},
    overrun: u32 = 0,
};

/// A process starts without armed timers. IDs advance independently of
/// slot reuse so delayed syscalls cannot address a replacement by mistake.
pub const Table = struct {
    legacy: [3]Timer = @splat(.{}),
    slots: [capacity]Slot = @splat(.{}),
    sleepers: std.DoublyLinkedList = .{},
    next_id: u32 = 1,
    tracked: bool = false,
    cpu_warning: ?u64 = null,

    /// Include unpublished reservations while a creator copies the ID.
    pub fn reservedCount(self: *const Table) usize {
        var count: usize = 0;
        for (&self.slots) |*slot| {
            if (slot.id != 0) count += 1;
        }
        return count;
    }

    fn find(self: *Table, id: u32) ?*Slot {
        if (id == 0) return null;
        for (&self.slots) |*slot| if (slot.id == id) return slot;
        return null;
    }

    /// Borrow a published slot under the lifecycle lock.
    pub fn lookup(self: *Table, id: u32) ?*Slot {
        const slot = self.find(id) orelse return null;
        return if (slot.creating) null else slot;
    }

    /// Reserve an unpublished timer id.
    pub fn reserve(self: *Table) error{WouldBlock}!*Slot {
        for (&self.slots) |*slot| {
            if (slot.id != 0) continue;
            while (true) {
                const id = self.next_id;
                self.next_id = if (id == std.math.maxInt(i32)) 1 else id + 1;
                if (self.find(id) != null) continue;
                slot.id = id;
                return slot;
            }
        }
        return error.WouldBlock;
    }

    /// Check for active schedules, CPU warnings and sleepers.
    pub fn armed(self: *const Table) bool {
        if (self.cpu_warning != null or self.sleepers.first != null) return true;
        for (&self.legacy) |*schedule| if (schedule.next_ns != null) return true;
        for (&self.slots) |*slot| if (slot.target.sig != 0 and slot.schedule.next_ns != null) return true;
        return false;
    }

    /// Publish changes in the number of armed processes.
    pub fn track(self: *Table) void {
        const active = self.armed();
        if (active == self.tracked) return;
        self.tracked = active;
        if (active) {
            _ = active_owners.fetchAdd(1, .release);
        } else {
            const count = active_owners.fetchSub(1, .release);
            std.debug.assert(count > 0);
        }
    }

    /// Record the actual delivery, including a successful signalfd copy.
    pub fn delivered(self: *Table, event: Event) void {
        if (event.code != abi.SI_TIMER) return;
        if (self.find(@truncate(event.sender))) |slot| slot.overrun = @truncate(event.sender >> 32);
    }
};

/// Skip the lifecycle lock on ticks with no armed processes.
pub fn anyActive() bool {
    return active_owners.load(.acquire) != 0;
}

//! Layer 3 read-only MC146818 clock. The RTC service holds its IRQ-safe
//! lock while using the shared index register. Retry during rollovers.

const hal = @import("../../hal/hal.zig");
const Date = @import("../../abi/calendar.zig").Date;
const Device = @import("rtc.zig").Device;

fn read(index: u8) u8 {
    hal.Port.write(u8, 0x70, index);
    return hal.Port.read(u8, 0x71);
}

fn decode(value: u8, binary: bool) ?u8 {
    if (binary) return value;
    if (value >> 4 > 9 or value & 15 > 9) return null;
    return (value >> 4) * 10 + (value & 15);
}

const Fields = struct {
    second: u8,
    minute: u8,
    hour: u8,
    day: u8,
    month: u8,
    year: u8,
    century: ?u8,
    control: u8,

    fn seconds(self: Fields) ?u64 {
        const binary = self.control & 4 != 0;
        const date = decode(self.year, binary) orelse return null;
        const century: u16 = if (self.century) |number| decode(number, binary) orelse return null else 20;
        if (century > 25 or date > 99) return null;
        var hour = decode(self.hour & 0x7f, binary) orelse return null;
        if (self.control & 2 == 0) {
            if (hour == 0 or hour > 12) return null;
            hour = hour % 12 + @as(u8, if (self.hour & 0x80 != 0) 12 else 0);
        } else if (self.hour & 0x80 != 0) return null;
        const utc = Date{
            .year = century * 100 + date,
            .month = decode(self.month, binary) orelse return null,
            .day = decode(self.day, binary) orelse return null,
            .hour = hour,
            .minute = decode(self.minute, binary) orelse return null,
            .second = decode(self.second, binary) orelse return null,
        };
        const value = utc.toUnix() orelse return null;
        return if (value < 0) null else @intCast(value);
    }
};

/// The century byte index comes from the FADT, or zero when absent.
pub const Clock = struct {
    century: u8,

    /// Synchronize the initial sample to a second boundary before publication.
    /// Reading the whole-second counter midway through a tick would shift
    /// the system epoch backwards by the unknown fraction of that tick.
    pub fn device(self: *Clock) ?Device {
        const start = hal.Time.readCounter();
        const first = sample(self);
        if (first == 0) return null;
        const hz = hal.Time.frequency();
        while (hal.Time.readCounter() -% start < hz + hz / 4) {
            const poll = hal.Time.readCounter();
            while (hal.Time.readCounter() -% poll < hz / 10000) hal.Cpu.pause();
            if (sample(self) == first +| 1_000_000_000) return .{ .context = self, .sample = sample };
        }
        return null;
    }

    fn sample(ctx: *anyopaque) u64 {
        const self: *const Clock = @ptrCast(ctx);
        for (0..10000) |_| {
            if (read(0x0a) & 0x80 != 0) continue;
            const fields = Fields{
                .second = read(0),
                .minute = read(2),
                .hour = read(4),
                .day = read(7),
                .month = read(8),
                .year = read(9),
                .century = if (self.century == 0) null else read(self.century),
                .control = read(0x0b),
            };
            if (read(0x0a) & 0x80 != 0 or read(0) != fields.second) continue;
            return (fields.seconds() orelse return 0) *| 1_000_000_000;
        }
        return 0;
    }
};

test "CMOS samples validate leap days, binary values and 12-hour transitions" {
    const t = @import("std").testing;
    var fields = Fields{ .control = 0, .year = 0x24, .century = 0x20, .month = 2, .day = 0x29, .hour = 0x12, .minute = 0, .second = 0 };
    try t.expectEqual(1709164800, fields.seconds().?);
    fields.hour = 0x92;
    try t.expectEqual(1709208000, fields.seconds().?);
    fields.minute = 0x1f;
    try t.expect(fields.seconds() == null);
    fields = .{ .control = 6, .year = 24, .century = null, .month = 2, .day = 29, .hour = 12, .minute = 0, .second = 0 };
    try t.expectEqual(1709208000, fields.seconds().?);
    fields.year = 23;
    try t.expect(fields.seconds() == null);
}

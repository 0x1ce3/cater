//! Layer 0 EFI handoff validation. Only the boot CPU reads firmware tables
//! through the initial HHDM. The clock adapter retains no bootloader pointers.

const std = @import("std");
const uefi = std.os.uefi;
const boot = @import("boot_info.zig");
const Clock = boot.FirmwareClock;
const Date = @import("../abi/calendar.zig").Date;

fn contains(ranges: []const Clock.Range, pa: u64, size: usize, kind: @FieldType(Clock.Range, "kind")) bool {
    for (ranges) |range| {
        if (range.kind != kind or pa < range.base.value) continue;
        if (size <= range.pages * 4096 -| (pa - range.base.value)) return true;
    }
    return false;
}

/// Validate a physical-mode EFI runtime map and the GetTime entry point.
/// The caller provides permanent storage for the normalized regions.
pub fn clock(system: *const anyopaque, bytes: []const u8, stride: usize, storage: []Clock.Range) ?Clock {
    const Desc = uefi.tables.MemoryDescriptor;
    if (stride < @sizeOf(Desc) or bytes.len % stride != 0) return null;
    var count: usize = 0;
    var offset: usize = 0;
    while (offset < bytes.len) : (offset += stride) {
        const desc = std.mem.bytesToValue(Desc, bytes[offset..][0..@sizeOf(Desc)]);
        if (!desc.attribute.memory_runtime) continue;
        const pa = desc.physical_start;
        if (count == storage.len or pa & 4095 != 0 or pa >= 1 << 48 or
            desc.number_of_pages == 0 or desc.number_of_pages > ((@as(u64, 1) << 48) - pa) / 4096) return null;
        storage[count] = .{
            .base = .fromInt(pa),
            .pages = desc.number_of_pages,
            .kind = switch (desc.type) {
                .runtime_services_code => .code,
                .runtime_services_data => .data,
                .memory_mapped_io => .device,
                else => return null,
            },
        };
        count += 1;
    }
    if (count == 0) return null;
    const ranges = storage[0..count];
    const System = uefi.tables.SystemTable;
    const Services = uefi.tables.RuntimeServices;
    if (!std.mem.isAligned(@intFromPtr(system), @alignOf(System))) return null;
    const table: *const System = @ptrCast(@alignCast(system));
    if (table.hdr.signature != System.signature or table.hdr.header_size < @sizeOf(System)) return null;
    const phys = @intFromPtr(table.runtime_services);
    if (!std.mem.isAligned(phys, @alignOf(Services)) or !contains(ranges, phys, @sizeOf(Services), .data)) return null;
    const services = boot.PhysAddr.fromInt(phys).toPtr(Services);
    if (services.hdr.signature != Services.signature or services.hdr.header_size < @sizeOf(Services)) return null;
    const entry = @intFromPtr(services._getTime);
    if (entry & 3 != 0 or !contains(ranges, entry, 4, .code)) return null;
    return .{ .ranges = ranges, .entry = .fromInt(entry), .sample = sample };
}

// Only the clock service calls this with IRQs masked, in its private root.
fn sample(entry: boot.VirtAddr) ?u64 {
    const get: @FieldType(uefi.tables.RuntimeServices, "_getTime") = @ptrFromInt(entry.value);
    var value: uefi.Time = undefined;
    if (get(&value, null) != .success) return null;
    return toUnixNs(value);
}

fn toUnixNs(value: uefi.Time) ?u64 {
    const date: Date = .{
        .year = value.year,
        .month = value.month,
        .day = value.day,
        .hour = value.hour,
        .minute = value.minute,
        .second = value.second,
    };
    const offset: i64 = if (value.timezone == uefi.Time.unspecified_timezone) 0 else value.timezone;
    if (@abs(offset) > 1440 or value.nanosecond >= std.time.ns_per_s) return null;
    const seconds = (date.toUnix() orelse return null) - 60 * offset;
    if (seconds < 0) return null;
    const ns = std.math.mul(u64, @intCast(seconds), std.time.ns_per_s) catch return null;
    return std.math.add(u64, ns, value.nanosecond) catch null;
}

test "EFI clock rejects short records and overflowing runtime ranges before dereferencing tables" {
    const t = std.testing;
    const Desc = uefi.tables.MemoryDescriptor;
    var desc = std.mem.zeroes(Desc);
    var storage: [1]Clock.Range = undefined;
    const bytes = std.mem.asBytes(&desc);
    try t.expect(clock(&desc, bytes, 0, &storage) == null);
    try t.expect(clock(&desc, bytes[1..], bytes.len, &storage) == null);
    try t.expect(clock(&desc, bytes, bytes.len, &storage) == null);
    desc.attribute.memory_runtime = true;
    desc.type = .runtime_services_data;
    desc.physical_start = (1 << 48) - 4096;
    desc.number_of_pages = 2;
    try t.expect(clock(&desc, bytes, bytes.len, &storage) == null);
    desc.number_of_pages = 1;
    try t.expect(clock(&desc, bytes, bytes.len, storage[0..0]) == null);
    const ranges = [_]Clock.Range{.{ .base = .fromInt(4096), .pages = 1, .kind = .code }};
    try t.expect(contains(&ranges, 8188, 4, .code));
    try t.expect(!contains(&ranges, 8189, 4, .code));
    try t.expect(!contains(&ranges, 4096, 4, .data));
}

test "firmware time conversion validates calendar, timezone and range" {
    const t = std.testing;
    var value = std.mem.zeroes(uefi.Time);
    value.year = 2024;
    value.month = 2;
    value.day = 29;
    value.hour = 13;
    value.timezone = 60;
    value.nanosecond = 123;
    try t.expectEqual(1709208000000000123, toUnixNs(value).?);
    value.timezone = 1441;
    try t.expect(toUnixNs(value) == null);
    value.timezone = uefi.Time.unspecified_timezone;
    value.year = 2023;
    try t.expect(toUnixNs(value) == null);
    value.year = 9996;
    try t.expect(toUnixNs(value) == null);
}

//! Layer 3 firmware RTC. The BSP builds a private identity mapping for live
//! runtime services. The RTC lock serializes calls and prevents migration.
//! No user root contains any firmware identity mapping.

const hal = @import("../../hal/hal.zig");
const frame = @import("../../memory/frame.zig");
const kernel = @import("../../memory/kernel_space.zig");
const Clock = @import("../../boot/boot_info.zig").FirmwareClock;
const Device = @import("rtc.zig").Device;

const Service = struct {
    root: hal.Mmu.PageTableRoot,
    clock: Clock,
};

// Published once through the RTC service after a successful test sample.
var service: Service = undefined;

/// Retain only a working clock. Roll back the private tree on failure.
pub fn probe(clock: ?Clock) ?Device {
    if (!@hasDecl(hal.Mmu, "currentRoot")) return null;
    const source = clock orelse return null;
    const root = hal.Mmu.createUserRoot(kernel.rootPageTable(), frame.allocZeroedPage) catch return null;
    var retained = false;
    defer if (!retained) hal.Mmu.destroyUserRoot(root, frame.freeSinglePage);
    for (source.ranges) |range| {
        const flags: hal.mmu_types.PageFlags = .{
            .writable = range.kind != .code,
            .executable = range.kind == .code,
            .device = range.kind == .device,
        };
        for (0..range.pages) |index| {
            const phys = range.base.add(index * 4096);
            root.map(.fromInt(phys.value), phys, .size_4k, flags, frame.allocZeroedPage) catch return null;
        }
    }
    service = .{ .root = root, .clock = source };
    if (sample(&service) == 0) return null;
    retained = true;
    return .{ .context = &service, .sample = sample };
}

fn sample(ctx: *anyopaque) u64 {
    const state: *const Service = @ptrCast(@alignCast(ctx));
    const old = hal.Mmu.currentRoot();
    state.root.activate();
    defer old.activate();
    return state.clock.sample(state.clock.entry) orelse 0;
}

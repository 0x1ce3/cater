//! Layer 3 PCI boot resource planner. The BSP owns all input slices. Only
//! PCI bus addresses appear in spans. Host translation stays in pci_layout.
//! No configuration writes occur until every requested placement fits.

const std = @import("std");
const layout = @import("pci_layout.zig");
const Window = layout.Window;
const max32 = std.math.maxInt(u32);
const max64 = std.math.maxInt(u64);
const granule = 1 << 20;

/// An inclusive PCI memory range. Inclusive limits match bridge registers
/// and can describe an aperture ending at the last representable address.
pub const Span = struct {
    first: u64,
    last: u64,

    /// Form a range without wrapping the last byte.
    pub fn init(first: u64, bytes: u64) ?Span {
        if (bytes == 0 or first > max64 - (bytes - 1)) return null;
        return .{ .first = first, .last = first + (bytes - 1) };
    }

    /// Size of a range that fits in a host window.
    pub fn length(self: Span) u64 {
        return self.last - self.first + 1;
    }

    fn contains(self: Span, other: Span) bool {
        return self.first <= other.first and self.last >= other.last;
    }

    fn overlaps(self: Span, other: Span) bool {
        return self.first <= other.last and self.last >= other.first;
    }

    fn cover(self: Span, other: Span) Span {
        return .{ .first = @min(self.first, other.first), .last = @max(self.last, other.last) };
    }

    fn rounded(self: Span) Span {
        return .{ .first = self.first & ~@as(u64, granule - 1), .last = self.last | (granule - 1) };
    }
};

/// One memory decoder. A bridge window reserves parent space for exactly
/// one secondary bus. A ROM is a reservation only, never an assignment.
pub const Resource = struct {
    owner: usize,
    bus: u8,
    kind: enum { bar, rom, bridge },
    slot: u8 = 0,
    secondary: u8 = 0,
    wide: bool = false,
    prefetch: bool = false,
    bytes: u64 = 0,
    original: ?Span = null,
    span: ?Span = null,

    /// Whether a successful plan requires a configuration write.
    pub fn changed(self: Resource) bool {
        return !std.meta.eql(self.original, self.span);
    }

    /// Return a BAR only for the low slot of a measured, assigned region.
    pub fn bar(self: Resource) ?layout.Bar {
        if (self.kind != .bar) return null;
        const region = self.span orelse return null;
        return .{ .base = region.first, .size = region.length() };
    }
};

/// Decode a bridge memory base/limit pair. Only prefetchable windows may
/// implement the optional high dwords. A reversed range disables decoding.
pub fn bridgeSpan(low: u32, high_base: u32, high_limit: u32, wide: bool) !?Span {
    const expected: u32 = if (wide) 0x00010001 else 0;
    if (low & 0x000f000f != expected) return error.InvalidWindow;
    const first = (@as(u64, low & 0xfff0) << 16) | (if (wide) @as(u64, high_base) << 32 else 0);
    const last = (low & 0xfff00000) | @as(u64, granule - 1) | (if (wide) @as(u64, high_limit) << 32 else 0);
    if (first > last or (first == 0 and last == granule - 1)) return null;
    if (first == 0 and last == max64) return error.InvalidWindow;
    return .{ .first = first, .last = last };
}

/// Low dword of the 1 MiB-aligned bridge base and inclusive limit.
pub fn bridgeLow(span: Span, wide: bool) u32 {
    const bits: u32 = if (wide) 0x00010001 else 0;
    return @as(u32, @truncate(((span.first >> 16) & 0xfff0) | (span.last & 0xfff00000))) | bits;
}

/// Staged reservations for one PCI host with firmware-numbered buses.
pub const Plan = struct {
    root: u8,
    windows: []const Window,
    resources: []Resource,

    fn validHost(self: Plan) !void {
        if (self.windows.len == 0) return error.NoWindow;
        for (self.windows, 0..) |window, i| {
            const bus = Span.init(window.bus, window.size) orelse return error.InvalidWindow;
            const cpu = Span.init(window.phys.value, window.size) orelse return error.InvalidWindow;
            for (self.windows[0..i]) |other| {
                if (bus.overlaps(Span.init(other.bus, other.size).?) or
                    cpu.overlaps(Span.init(other.phys.value, other.size).?)) return error.ConflictingWindows;
            }
        }
    }

    fn fits(self: Plan, res: *const Resource, span: Span) bool {
        if (!res.wide and span.last > max32) return false;
        for (self.resources) |*other| {
            if (res == other or res.bus != other.bus) continue;
            if (other.span) |allocated| if (allocated.overlaps(span)) return false;
        }
        return true;
    }

    fn parent(self: Plan, child: u8, span: Span, prefetch: bool) ?*Resource {
        var exact: ?*Resource = null;
        var fallback: ?*Resource = null;
        for (self.resources) |*res| {
            if (res.kind != .bridge or res.secondary != child) continue;
            if (res.prefetch and !prefetch) continue;
            if (!res.wide and span.last > max32) continue;
            // A prefetchable resource can also live in an ordinary
            // forwarding aperture already reserved by the firmware.
            if (res.span) |w| if (w.contains(span)) return res;
            if (res.prefetch == prefetch) exact = res else fallback = res;
        }
        return exact orelse fallback;
    }

    // Walk toward the root without recursion. A trial computes the cost
    // in newly decoded bytes and rejects collisions at every ancestor.
    // A second identical walk installs only the winning placement.
    fn path(self: Plan, item: *Resource, candidate: Span, use_prefetch: bool, install: bool) ?u128 {
        var span = candidate;
        var res = item;
        var prefetch = use_prefetch;
        var cost: u128 = 0;
        while (true) {
            if (!self.fits(res, span)) return null;
            if (install) res.span = span;
            if (res.bus == self.root) {
                for (self.windows) |w| {
                    if (w.prefetch and !res.prefetch) continue;
                    if (Span.init(w.bus, w.size).?.contains(span)) return cost;
                }
                return null;
            }
            const upstream = self.parent(res.bus, span, prefetch) orelse return null;
            if (upstream.bus >= res.bus) return null;
            span = span.rounded();
            if (upstream.span) |old| span = span.cover(old);
            if (span.first == 0 and span.last == max64) return null;
            // Retain existing firmware apertures where possible. Two newly
            // opened paths have equal priority even if one was staged first.
            cost += span.length() - if (upstream.original) |old| old.length() else @as(u64, 0);
            prefetch = upstream.prefetch;
            res = upstream;
        }
    }

    const Choice = struct {
        span: Span,
        prefetch: bool,
        cost: u128,
    };

    fn consider(self: Plan, item: *Resource, start: u64, best: *?Choice) void {
        // Never assign bus address zero, which is indistinguishable from
        // the power-on BAR value to a subsequent driver.
        const mask = item.bytes - 1;
        const lower = @max(start, 1);
        if (lower > max64 - mask) return;
        const next = Span.init((lower + mask) & ~mask, item.bytes) orelse return;
        for ([_]bool{ true, false }) |preferred| {
            if (preferred and !item.prefetch) continue;
            const cost = self.path(item, next, preferred, false) orelse continue;
            if (best.*) |old| {
                if (cost > old.cost) continue;
                if (cost == old.cost) {
                    // Preserve scarce low MMIO space for 32-bit decoders.
                    if ((next.first > max32) != (old.span.first > max32)) {
                        if (next.first <= max32) continue;
                    } else if (preferred != old.prefetch) {
                        if (!preferred) continue;
                    } else if (next.first >= old.span.first) continue;
                }
            }
            best.* = .{ .span = next, .prefetch = preferred, .cost = cost };
        }
    }

    fn place(self: Plan, item: *Resource) !void {
        var best: ?Choice = null;
        // A free interval begins at a window edge or immediately after
        // a reservation. Include bridge alignment when a window must grow.
        for (self.windows) |w| {
            self.consider(item, w.bus, &best);
            self.consider(item, (w.bus +| (granule - 1)) & ~@as(u64, granule - 1), &best);
        }
        for (self.resources) |other| {
            const used = other.span orelse continue;
            if (other.kind == .bridge) self.consider(item, used.first, &best);
            if (used.last == max64) continue;
            const free = used.last + 1;
            self.consider(item, free, &best);
            self.consider(item, (free +| (granule - 1)) & ~@as(u64, granule - 1), &best);
        }
        const chosen = best orelse return error.NoSpace;
        _ = self.path(item, chosen.span, chosen.prefetch, true).?;
    }

    /// After a failed placement or verified rollback, ensure every
    /// firmware-owned span still has a complete path to a host window.
    pub fn firmwareRouted(self: Plan) bool {
        for (self.resources) |*r| {
            const span = r.original orelse continue;
            if (self.path(r, span, r.prefetch, false) != 0) return false;
        }
        return true;
    }

    /// Discard every staged change, including any grown bridge windows.
    pub fn reset(self: Plan) void {
        for (self.resources) |*r| r.span = r.original;
    }

    /// Preserve firmware assignments and plan unassigned BARs from the
    /// most constrained width first, largest alignment first within it.
    pub fn prepare(self: Plan) !void {
        self.reset();
        errdefer self.reset();
        try self.validHost();
        for (self.resources) |*r| {
            if (r.kind == .bar and (r.bytes < 16 or !std.math.isPowerOfTwo(r.bytes))) return error.InvalidBar;
            if (r.kind == .bridge and (r.secondary <= r.bus or (r.wide and !r.prefetch))) return error.InvalidBridge;
            const span = r.original orelse continue;
            if (span.first > span.last or (span.first == 0 and span.last == max64)) return error.InvalidWindow;
            if (r.kind == .bar and (span.first == 0 or span.length() != r.bytes or span.first & (r.bytes - 1) != 0)) return error.InvalidBar;
            if (r.kind == .bridge and !std.meta.eql(span.rounded(), span)) return error.InvalidWindow;
            if (!self.fits(r, span)) return error.ResourceConflict;
        }
        for (self.resources) |*r| {
            const span = r.span orelse continue;
            const mode = if (self.path(r, span, r.prefetch, false) != null) r.prefetch else false;
            if (self.path(r, span, mode, false) == null) return error.OutsideWindow;
            _ = self.path(r, span, mode, true).?;
        }
        while (true) {
            var best: ?*Resource = null;
            for (self.resources) |*r| {
                if (r.kind != .bar or r.span != null) continue;
                if (best) |old| {
                    if ((old.wide and !r.wide) or (old.wide == r.wide and r.bytes > old.bytes)) best = r;
                } else best = r;
            }
            try self.place(best orelse break);
        }
    }
};

const t = std.testing;

fn testWindow(bus: u64, size: u64) Window {
    return .{ .bus = bus, .phys = .fromInt(bus), .size = size, .prefetch = false };
}

fn aperture(bus: u8, secondary: u8, prefetch: bool) Resource {
    return .{ .kind = .bridge, .owner = 0, .bus = bus, .secondary = secondary, .prefetch = prefetch, .wide = prefetch };
}

fn request(bus: u8, bytes: u64, wide: bool) Resource {
    return .{ .kind = .bar, .owner = 1, .bus = bus, .bytes = bytes, .wide = wide, .prefetch = wide };
}

test "PCI recognizes unassigned BARs, upper halves and absent slots" {
    try t.expect(try layout.Bar.measure(0, 0) == null);
    const small = (try layout.Bar.measure(0, 0xfffff000)).?;
    try t.expectEqual(0, small.base);
    try t.expectEqual(4096, small.size);
    const large = (try layout.Bar.measure(12, 0xffff_fffe_0000_000c)).?;
    try t.expectEqual(0x2_0000_0000, large.size);
    try t.expectError(error.InvalidBar, layout.Bar.measure(0, 0xfff7_8000));
    try t.expectError(error.InvalidBar, layout.Bar.measure(0x1000, 0xffff_0000));
    try t.expectError(error.InvalidBar, layout.Bar.measure(1, 0xffff_f001));
}

test "PCI bridge base and inclusive limit include the optional upper pair" {
    const first = (try bridgeSpan(0x41204100, 0, 0, false)).?;
    try t.expectEqual(0x41000000, first.first);
    try t.expectEqual(0x412fffff, first.last);
    try t.expectEqual(0x41204100, bridgeLow(first, false));
    const high = (try bridgeSpan(0x0001fff1, 3, 4, true)).?;
    try t.expectEqual(0x3fff00000, high.first);
    try t.expectEqual(0x4000fffff, high.last);
    try t.expectEqual(0x0001fff1, bridgeLow(high, true));
    try t.expect(try bridgeSpan(0x0000fff0, 0, 0, false) == null);
    try t.expect(try bridgeSpan(0x0001fff1, 0, 0, true) == null);
    try t.expectError(error.InvalidWindow, bridgeSpan(0x40114000, 0, 0, true));
    try t.expect(Span.init(max64, 2) == null);
    try t.expectEqual(max64, Span.init(max64, 1).?.last);
}

test "PCI keeps firmware mappings and allocates constrained BARs first" {
    const windows = [_]Window{ testWindow(0x100000, 0x8000), testWindow(0x4_0000_0000, 0x4000) };
    var rows = [_]Resource{
        request(0, 0x4000, true),                                                         request(0, 0x1000, false),
        request(0, 0x4000, false),                                                        request(0, 0x1000, false),
        .{ .kind = .rom, .bus = 0, .owner = 2, .original = Span.init(0x106000, 0x2000) },
    };
    rows[1].original = Span.init(0x105000, 0x1000);
    const plan: Plan = .{ .root = 0, .windows = &windows, .resources = &rows };
    try plan.prepare();
    try t.expect(!rows[1].changed() and !rows[4].changed());
    try t.expectEqual(0x4_0000_0000, rows[0].bar().?.base);
    try t.expectEqual(0x100000, rows[2].bar().?.base);
    try t.expectEqual(0x104000, rows[3].bar().?.base);
    try plan.prepare();
    try t.expectEqual(0x104000, rows[3].bar().?.base);
    plan.reset();
    try t.expect(rows[0].bar() == null and rows[1].bar() != null);
}

test "PCI allocates nested windows around a framebuffer and sibling reservations" {
    const windows = [_]Window{ testWindow(0x40000000, 0x1200000), testWindow(0x4_0000_0000, 0x200000) };
    var rows = [_]Resource{
        request(0, 0x1000000, false), aperture(0, 1, false),     aperture(0, 1, true),
        aperture(1, 2, false),        aperture(1, 2, true),      request(2, 0x1000, false),
        request(2, 0x4000, true),     request(2, 0x1000, false), aperture(0, 3, false),
    };
    rows[0].original = Span.init(0x40000000, 0x1000000);
    rows[8].original = Span.init(0x41000000, granule);
    rows[6].prefetch = false;
    const plan: Plan = .{ .root = 0, .windows = &windows, .resources = &rows };
    try plan.prepare();
    try t.expectEqual(0x41100000, rows[5].bar().?.base);
    try t.expectEqual(0x41101000, rows[7].bar().?.base);
    try t.expectEqual(granule, rows[1].span.?.length());
    try t.expectEqual(rows[1].span.?, rows[3].span.?);
    try t.expect(rows[3].span.?.contains(rows[5].span.?));
    // The first request fits the existing ordinary memory window. A
    // larger one must use both prefetchable bridges above 4 GiB.
    try t.expect(rows[3].span.?.contains(rows[6].span.?));
    try t.expect(rows[4].span == null);
    rows[6].prefetch = true;
    rows[6].bytes = 2 * granule;
    try plan.prepare();
    try t.expectEqual(0x4_0000_0000, rows[6].span.?.first);
    try t.expectEqual(rows[2].span.?, rows[4].span.?);
    try t.expect(rows[4].span.?.contains(rows[6].span.?));
    try t.expect(!rows[3].span.?.overlaps(rows[4].span.?));
    try t.expect(!rows[0].changed() and !rows[8].changed());
}

test "PCI reuses and enlarges compatible windows without moving assigned children" {
    const windows = [_]Window{testWindow(0x20000000, 8 * granule)};
    var rows = [_]Resource{
        aperture(0, 3, false), request(3, 0x1000, false), request(3, 0x4000, true),
    };
    rows[0].original = Span.init(0x20300000, granule);
    rows[1].original = Span.init(0x20300000, 0x1000);
    const plan: Plan = .{ .root = 0, .windows = &windows, .resources = &rows };
    try plan.prepare();
    try t.expectEqual(0x20304000, rows[2].span.?.first);
    try t.expect(!rows[0].changed());
    rows[2].bytes = 2 * granule;
    try plan.prepare();
    try t.expect(rows[0].changed() and !rows[1].changed());
    try t.expect(rows[0].span.?.contains(rows[1].span.?));
    try t.expect(rows[0].span.?.contains(rows[2].span.?));
}

test "PCI rejects overlapping windows, conflicting peers and partial layouts atomically" {
    var windows = [_]Window{ testWindow(0x300000, granule), testWindow(0x100000000, granule) };
    var rows = [_]Resource{ aperture(0, 1, false), request(1, granule, false), request(1, 4096, false) };
    const plan: Plan = .{ .root = 0, .windows = &windows, .resources = &rows };
    try t.expectError(error.NoSpace, plan.prepare());
    for (rows) |r| try t.expect(!r.changed());
    windows[0].size += granule;
    try plan.prepare();
    try t.expectEqual(2 * granule, rows[0].span.?.length());
    rows[1].original = Span.init(0x300000, granule);
    rows[2].original = Span.init(0x300000, 4096);
    try t.expectError(error.ResourceConflict, plan.prepare());
    for (rows) |r| try t.expect(!r.changed());
    windows[1].phys = windows[0].phys;
    try t.expectError(error.ConflictingWindows, plan.prepare());
    windows[1].phys = .fromInt(max64);
    try t.expectError(error.InvalidWindow, plan.prepare());
    windows[1] = testWindow(0x400000, granule);
    try t.expectError(error.ConflictingWindows, plan.prepare());
}

test "PCI checks non-identity translation, missing upstream paths and 32-bit limits" {
    const windows = [_]Window{.{ .bus = 0x200000000, .phys = .fromInt(0x40000000), .size = granule, .prefetch = true }};
    const phys = windows[0].map(0x200000040, 32).?;
    try t.expectEqual(0x40000040, phys.value);
    var rows = [_]Resource{request(4, 4096, false)};
    const plan: Plan = .{ .root = 4, .windows = &windows, .resources = &rows };
    try t.expectError(error.NoSpace, plan.prepare());
    rows[0].wide = true;
    try t.expectError(error.NoSpace, plan.prepare());
    rows[0].prefetch = true;
    try plan.prepare();
    try t.expectEqual(0x200000000, rows[0].span.?.first);
    rows[0].bus = 7;
    try t.expectError(error.NoSpace, plan.prepare());
    rows[0].original = Span.init(0x200000000, 4096);
    try t.expectError(error.OutsideWindow, plan.prepare());
}

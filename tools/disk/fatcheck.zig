//! Host CLI for offline FAT disks. Reads use immutable projections. Only
//! explicit creation and copy commands can publish a new output image.

const std = @import("std");
const images = @import("disk_tools").images;
const disk = @import("disk_tools").inspect;
const usage =
    \\Usage: fatcheck [--json] [image]
    \\       fatcheck --create fat12|fat16|fat32|exfat NEW
    \\       fatcheck --protect SOURCE NEW
    \\       fatcheck --export SOURCE NEW
    \\Inspect a stopped FAT data disk (default .cater/disks/fat32.img or existing cater-fat32.img).
    \\Exit codes: 0 clean, 1 recovery pending, 2 corrupt, 3 usage or I/O error.
    \\
;

fn run(init: std.process.Init) !u8 {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    const out = std.Io.File.stdout();
    if (args.len == 4) {
        const action = args[1];
        if (std.mem.eql(u8, action, "--create")) {
            const family = std.meta.stringToEnum(images.Family, args[2]) orelse return error.InvalidArguments;
            try images.create(init.io, alloc, args[3], family);
            return 0;
        }
        const protect = std.mem.eql(u8, action, "--protect");
        if (protect or std.mem.eql(u8, action, "--export")) {
            try images.copy(init.io, alloc, args[2], args[3], protect, null);
            return 0;
        }
    }
    var json = false;
    var image: ?[]const u8 = null;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try out.writeStreamingAll(init.io, usage);
            return 0;
        } else if (std.mem.eql(u8, arg, "--json") and !json) {
            json = true;
        } else if (arg.len != 0 and arg[0] != '-' and image == null) {
            image = arg;
        } else {
            std.debug.print("{s}", .{usage});
            return 3;
        }
    }
    const path = image orelse (try @import("disk_tools").paths.resolve(init.io, .cwd(), "fat32")).path;
    const result = disk.check(init.io, std.heap.page_allocator, path) catch |err| {
        std.debug.print("fatcheck: {s}: {s}\n", .{ path, @errorName(err) });
        return 3;
    };
    const report = result.report;
    const digest = try std.fmt.allocPrint(alloc, "{x}", .{result.digest});
    if (json) {
        const bytes = try std.json.Stringify.valueAlloc(alloc, .{ .image = path, .sha256 = digest, .unchanged = true, .report = report }, .{});
        try out.writeStreamingAll(init.io, bytes);
        try out.writeStreamingAll(init.io, "\n");
    } else {
        var buffer: [2048]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        try w.print("{s} {s}  sectors={d} fat_sectors={d}\n", .{ if (report.family) |family| family.label() else "FAT", @tagName(report.status), report.sectors, report.fat_sectors });
        if (report.problem) |problem| {
            const loc = report.location.?;
            try w.print("{s}  sector={d}", .{ problem, loc.sector });
            if (loc.slot) |slot| try w.print(" slot={d}", .{slot});
            if (loc.cluster) |cluster| try w.print(" cluster={d}", .{cluster});
            if (loc.other_sector) |other| try w.print(" other_sector={d}", .{other});
            if (loc.other_slot) |other| try w.print(" other_slot={d}", .{other});
            if (report.orphan_clusters != 0) try w.print(" orphans={d}", .{report.orphan_clusters});
            try w.writeAll("\n");
        } else {
            if (report.status != .clean) try w.writeAll("Recovery pending. Counts show the projected state after recovery.\n");
            try w.print("files={d} directories={d} long_names={d} bytes={d} used_clusters={d} free_clusters={d}\n", .{
                report.files, report.directories, report.long_names, report.bytes, report.used_clusters, report.free_clusters,
            });
        }
        try w.print("SHA-256 {s}  unchanged\n", .{digest});
        try out.writeStreamingAll(init.io, w.buffered());
    }
    return switch (report.status) {
        .clean => 0,
        .replay => 1,
        .corrupt => 2,
    };
}

/// Preserve distinct exit statuses for recovery, corruption and host errors.
pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.debug.print("fatcheck: {s}\n", .{@errorName(err)});
        return 3;
    };
}

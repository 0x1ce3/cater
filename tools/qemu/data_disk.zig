//! Host-side data volume selection for QEMU. Every boot fixture owns
//! its disk. A persistent path must match the selected filesystem family.

const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const tools = @import("disk_tools");
const fat = tools.images;
const ext = tools.ext;
const inspect = @import("disk_tools").inspect;

/// Never silently open an existing volume as a different filesystem.
pub const Choice = union(enum) {
    fat: fat.Family,
    ext: ext.Family,

    /// Parse a family without treating exFAT as a member of the ext family.
    pub fn parse(arg: []const u8) ?Choice {
        if (std.meta.stringToEnum(fat.Family, arg)) |kind| return .{ .fat = kind };
        if (std.meta.stringToEnum(ext.Family, arg)) |kind| return .{ .ext = kind };
        return null;
    }

    /// Use the lower-case name in build flags and paths.
    pub fn name(self: Choice) []const u8 {
        return switch (self) {
            inline else => |kind| @tagName(kind),
        };
    }

    /// Create only new private volumes and new persistent disks.
    pub fn create(self: Choice, io: Io, alloc: mem.Allocator, path: []const u8, seed: ?[]const u8) !void {
        switch (self) {
            .ext => |kind| try ext.create(io, alloc, path, seed, kind),
            .fat => |kind| if (seed) |src| try fat.copy(io, alloc, src, path, true, kind) else try fat.create(io, alloc, path, kind),
        }
    }

    /// Inspect an offline volume without applying pending recovery.
    pub fn verify(self: Choice, io: Io, alloc: mem.Allocator, path: []const u8) !void {
        const actual = switch (self) {
            .ext => @tagName((try ext.check(io, alloc, path)).family),
            .fat => @tagName((try fat.check(io, alloc, path)).family),
        };
        if (!mem.eql(u8, self.name(), actual)) return error.WrongFilesystem;
    }

    /// Audit every scratch disk. Only the setup boot stages a recovery test.
    pub fn afterBoot(self: Choice, io: Io, alloc: mem.Allocator, path: []const u8, log: []const u8, phase: enum { setup, restore, import }) !void {
        const restored = phase == .restore;
        const label = switch (self) {
            .fat => |kind| kind.label(),
            .ext => |kind| @tagName(kind),
        };
        const mount = try std.fmt.allocPrint(alloc, "Mounted /data ({s})", .{label});
        if (mem.indexOf(u8, log, mount) == null) return error.MountFailed;
        const recovery = try std.fmt.allocPrint(alloc, "{s} recovery completed", .{if (self == .ext) "ext" else label});
        if ((mem.indexOf(u8, log, recovery) != null) != restored) return error.RecoveryFailed;
        switch (self) {
            .ext => |family| {
                const checked = try ext.check(io, alloc, path);
                if (checked.pending != 0 or checked.family != family or !checked.protected) return error.ExtAuditFailed;
                if (phase == .import) return;
                const pass = if (restored) @as([]const u8, "ext restore passed") else "ext setup passed";
                if (mem.indexOf(u8, log, pass) == null) return error.ExtProbeFailed;
                // Two non-adjacent data blocks plus indirect indexes for
                // non-extent files, reported in 512-byte Linux units.
                const units: u32 = if (family == .ext4) 2 else 5;
                const expected = try std.fmt.allocPrint(alloc, "sparse sectors={d} end", .{units * checked.unit / 512});
                if (mem.indexOf(u8, log, expected) == null) return error.ExtAllocationFailed;
                if (!restored) try tools.interruptExt(io, alloc, path);
            },
            .fat => |family| {
                const report = try fat.check(io, alloc, path);
                if (report.pending or report.family != family or !report.protected) return error.FatAuditFailed;
                if (family == .fat32) {
                    const checked = try inspect.expect(io, path, .clean);
                    if (phase == .import and checked.files != 1) return error.MediaTestFailed;
                }
                if (phase == .setup) {
                    try tools.interruptFat(io, alloc, path);
                    if (!(try fat.check(io, alloc, path)).pending) return error.MissedInterruption;
                }
            },
        }
    }
};

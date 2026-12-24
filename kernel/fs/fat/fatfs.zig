//! Layer 3 typed binding for FatFs. Each volume owns a drive slot and
//! serializes file operations through the VFS mutex. The registration guard
//! protects the library mount id. No registry lock spans regular file I/O.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const Error = @import("../vfs/vnode.zig").VfsError;
const Storage = @import("storage.zig");
const Session = opaque {};
const Driver = @This();

comptime {
    _ = @import("../runtime.zig");
}

/// FatFs detects the actual type from its boot record and cluster count.
pub const Family = enum(u8) {
    fat12 = 1,
    fat16 = 2,
    fat32 = 3,
    exfat = 4,

    /// Standard display name used by guest and host diagnostics.
    pub fn label(self: Family) []const u8 {
        return switch (self) {
            .fat12 => "FAT12",
            .fat16 => "FAT16",
            .fat32 => "FAT32",
            .exfat => "exFAT",
        };
    }
};

/// Values and copied names. No cached FatFs window pointer escapes to Zig.
pub const Entry = extern struct {
    size: u64,
    allocation: u64,
    index: u32,
    first: u32,
    directory: u8,
    flags: u8,
    readonly: u8,
    has_long_name: u8,
    dates: [32]u8,
    name: [766]u8,
    alias: [37]u8,
};

const Geometry = extern struct {
    kind: u32,
    unit: u32,
    free: u32,
    clusters: u32,
    fat_sectors: u32,
};

extern fn cater_fat_open(**Session, *Driver, u32, u8, u8, *Geometry) c_int;
extern fn cater_fat_claim(*Session, ?*const Entry, [*]u8, *u32) c_int;
extern fn cater_fat_verify(*Session, [*]const u8, u32) c_int;
extern fn cater_fat_metadata(*Session, *[2]u32) void;
extern fn cater_fat_close(*Session) void;
extern fn cater_fat_begin(*Session, u32) void;
extern fn cater_fat_abort(*Session) void;
extern fn cater_fat_finish(*Session, *u32) c_int;
extern fn cater_fat_next([*:0]const u8, *u32, *Entry) c_int;
extern fn cater_fat_entry([*:0]const u8, ?*Entry, ?*const [32]u8, u8) c_int;
extern fn cater_fat_create([*:0]const u8, bool) c_int;
extern fn cater_fat_read([*:0]const u8, u64, [*]u8, u32, *u32) c_int;
extern fn cater_fat_write([*:0]const u8, u64, ?[*]const u8, u32) c_int;
extern fn f_unlink([*:0]const u8) c_int;
extern fn f_rename([*:0]const u8, [*:0]const u8) c_int;

var registering: std.atomic.Value(bool) = .init(false);
var slots: std.atomic.Value(u16) = .init(0);

session: *Session,
slot: u8,
family: Family,
unit: u32,
free: u32,
clusters: u32 = 0,
fat_sectors: u32 = 0,
port: union(enum) { format: block.Device, mounted: *Storage },
fault: ?Error = null,

export fn cater_fat_io(self: *Driver, sector: u32, count: u32, data: [*]block.Sector, writing: bool) bool {
    switch (self.port) {
        .mounted => |s| return s.io(sector, data[0..count], writing),
        .format => |disk| {
            for (data[0..count], 0..) |*buf, i| {
                const res = if (writing) disk.write(sector + i, buf) else disk.read(sector + i, buf);
                res catch |e| {
                    self.fault = e;
                    return false;
                };
            }
        },
    }
    return true;
}

fn check(self: *Driver, rc: c_int) Error!void {
    if (self.fault) |err| return err;
    if (self.port == .mounted) {
        if (self.port.mounted.fault) |e| return e;
    }
    return switch (rc) {
        0 => {},
        4, 5 => error.NotFound,
        6, 19 => error.InvalidPath,
        7 => error.NoSpace,
        8 => error.AlreadyExists,
        10 => error.ReadOnlyFs,
        13, 14 => error.NotSupported,
        15, 16, 18 => error.Busy,
        17 => error.OutOfMemory,
        else => error.IoError,
    };
}

fn register(self: *Driver, count: u32, kind: u8) Error!void {
    if (registering.swap(true, .acquire)) return error.Busy;
    defer registering.store(false, .release);
    const slot = @ctz(~slots.load(.acquire));
    if (slot >= 10) return error.Busy;
    self.slot = @intCast(slot);
    const bit = @as(u16, 1) << @intCast(slot);
    _ = slots.fetchOr(bit, .acq_rel);
    errdefer _ = slots.fetchAnd(~bit, .release);
    var geometry: Geometry = undefined;
    const rc = cater_fat_open(&self.session, self, count, self.slot, kind, &geometry);
    errdefer if (rc == 0) cater_fat_close(self.session);
    try self.check(rc);
    self.family = @fromBackingInt(@intCast(geometry.kind));
    self.unit = geometry.unit;
    self.free = geometry.free;
    self.clusters = geometry.clusters;
    self.fat_sectors = geometry.fat_sectors;
}

/// Register only a fully initialized storage adapter at its final address.
pub fn mount(self: *Driver, port: *Storage) Error!void {
    self.* = .{ .session = undefined, .slot = undefined, .family = undefined, .unit = 0, .free = 0, .port = .{ .mounted = port } };
    try self.register(port.sectors, 0);
}

/// Run the upstream formatter on a caller-owned fresh host image.
pub fn format(self: *Driver, disk: block.Device, family: Family) Error!void {
    if (disk.sectors > std.math.maxInt(u32)) return error.NotSupported;
    self.* = .{ .session = undefined, .slot = undefined, .family = family, .unit = 0, .free = 0, .port = .{ .format = disk } };
    try self.register(@intCast(disk.sectors), @backingInt(family));
}

/// Release the FatFs drive slot once the directory tree is no longer in use.
pub fn deinit(self: *Driver) void {
    cater_fat_close(self.session);
    _ = slots.fetchAnd(~(@as(u16, 1) << @intCast(self.slot)), .release);
}

/// Qualify a library-internal path with the current logical drive number.
pub fn prefix(self: *const Driver) [2]u8 {
    return .{ '0' + self.slot, ':' };
}

/// Per-mount bitset for validation of all visible and hidden cluster chains.
pub const Claims = struct {
    bits: []u8,
    total: u32 = 0,
};

/// Claim a complete chain or the fixed root and system allocation streams.
pub fn claim(self: *Driver, entry: ?*const Entry, owners: *Claims) Error!void {
    std.debug.assert(owners.bits.len == (self.clusters + 7) / 8);
    try self.check(cater_fat_claim(self.session, entry, owners.bits.ptr, &owners.total));
}

/// Check for lost clusters and compare the FAT copies or exFAT bitmap.
pub fn verify(self: *Driver, owners: Claims) Error!void {
    try self.check(cater_fat_verify(self.session, owners.bits.ptr, owners.total));
}

/// Locate the allocation table and root for host fault injection.
pub fn metadata(self: *const Driver) [2]u32 {
    var sectors: [2]u32 = undefined;
    cater_fat_metadata(self.session, &sectors);
    return sectors;
}

/// Start a private sector transaction with synchronized free-space hints.
pub fn begin(self: *Driver, free: u32) void {
    cater_fat_begin(self.session, free);
    self.port.mounted.writing = true;
}

/// Cancel an edit before publishing any namespace change.
pub fn abort(self: *Driver) void {
    self.port.mounted.finish();
    cater_fat_abort(self.session);
}

/// Drain the filesystem window before handing the edit to durable storage.
pub fn finish(self: *Driver) Error!u32 {
    var free: u32 = undefined;
    try self.check(cater_fat_finish(self.session, &free));
    return free;
}

/// Read one directory record and advance the opaque byte cursor.
pub fn next(self: *Driver, path: [:0]const u8, cursor: *u32, out: *Entry) Error!bool {
    const rc = cater_fat_next(path.ptr, cursor, out);
    if (rc == 4) return false;
    try self.check(rc);
    return true;
}

/// Translate a canonical name or alias to its directory record.
pub fn info(self: *Driver, path: [:0]const u8, out: *Entry) Error!void {
    try self.check(cater_fat_entry(path.ptr, out, null, 0));
}

/// Write selected calendar fields using the library's directory window.
pub fn stamp(self: *Driver, path: [:0]const u8, bytes: *const [32]u8, mask: u8) Error!void {
    try self.check(cater_fat_entry(path.ptr, null, bytes, mask));
}

/// Create a new directory or empty regular file.
pub fn create(self: *Driver, path: [:0]const u8, dir: bool) Error!void {
    try self.check(cater_fat_create(path.ptr, dir));
}

/// Delete a closed file or an empty directory.
pub fn unlink(self: *Driver, path: [:0]const u8) Error!void {
    try self.check(f_unlink(path.ptr));
}

/// Move a record within the drive selected by the source path.
pub fn rename(self: *Driver, src: [:0]const u8, dst: [:0]const u8) Error!void {
    try self.check(f_rename(src.ptr, dst.ptr));
}

/// Read up to EOF and report the number of bytes copied.
pub fn read(self: *Driver, path: [:0]const u8, offset: u64, dst: []u8) Error!usize {
    var n: u32 = 0;
    try self.check(cater_fat_read(path.ptr, offset, dst.ptr, @intCast(@min(dst.len, std.math.maxInt(u32))), &n));
    return n;
}

/// Write the whole slice. A null source specifies truncate or zero extension.
pub fn write(self: *Driver, path: [:0]const u8, offset: u64, src: ?[]const u8) Error!void {
    if (src) |bytes| {
        if (bytes.len > std.math.maxInt(u32)) return error.NoSpace;
        try self.check(cater_fat_write(path.ptr, offset, bytes.ptr, @intCast(bytes.len)));
    } else try self.check(cater_fat_write(path.ptr, offset, null, 0));
}

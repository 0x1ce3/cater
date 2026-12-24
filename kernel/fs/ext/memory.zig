//! Layer 3 sparse block storage for volatile ext2 and detached ext files.
//! The mount mutex excludes readers until every page of an edit is ready.
//! Only the formatter may write sectors before the mount becomes visible.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const journal = @import("../block_journal.zig");
const Block = journal.Block;
const Sector = block.Sector;
const Allocator = std.mem.Allocator;
const size = @sizeOf(Block);
const sectors = size / @sizeOf(Sector);
const capacity = 64 * 1024 * 1024 / size;

/// Sparse pages indexed by logical block number. The inode owns the EOF.
pub const Pages = struct {
    blocks: std.AutoHashMapUnmanaged(u32, *Block) = .empty,

    /// Drop all pages after the final release or an aborted snapshot.
    pub fn deinit(self: *Pages, allocator: Allocator) void {
        var iter = self.blocks.valueIterator();
        while (iter.next()) |value| allocator.destroy(value.*);
        self.blocks.deinit(allocator);
    }

    /// Number of occupied 512-byte sectors, excluding holes.
    pub fn sectorsUsed(self: *const Pages) u32 {
        return self.blocks.count() * sectors;
    }

    /// Allocate one zero-filled page in an unpublished file or device.
    pub fn add(self: *Pages, allocator: Allocator, index: u32) !*Block {
        const data = try allocator.create(Block);
        errdefer allocator.destroy(data);
        try self.blocks.putNoClobber(allocator, index, data);
        @memset(data, 0);
        return data;
    }

    fn release(self: *Pages, allocator: Allocator, index: u32) void {
        if (self.blocks.fetchRemove(index)) |entry| allocator.destroy(entry.value);
    }

    /// Copy bytes from an inode range that the caller clipped to EOF.
    pub fn read(self: *const Pages, offset: u64, out: []u8) void {
        var done: usize = 0;
        while (done < out.len) {
            const pos = offset + done;
            const start = pos % size;
            const dst = out[done..][0..@min(size - start, out.len - done)];
            if (self.blocks.get(@intCast(pos / size))) |p| {
                @memcpy(dst, p[start..][0..dst.len]);
            } else @memset(dst, 0);
            done += dst.len;
        }
    }

    /// Replace a range in a detached file only after all allocations succeed.
    pub fn write(self: *Pages, allocator: Allocator, offset: u64, src: []const u8) !void {
        if (src.len == 0) return;
        var edit: Reservation = .{ .pages = self, .allocator = allocator };
        defer edit.deinit();
        errdefer edit.rollback();
        for (offset / size..(offset + src.len - 1) / size + 1) |i| try edit.reserve(@intCast(i));
        var done: usize = 0;
        while (done < src.len) {
            const pos = offset + done;
            const start = pos % size;
            const p = self.blocks.get(@intCast(pos / size)).?;
            const n = @min(size - start, src.len - done);
            @memcpy(p[start..][0..n], src[done..][0..n]);
            done += n;
        }
    }

    /// Release a discarded suffix and clear the retained partial block.
    pub fn shrink(self: *Pages, allocator: Allocator, old: u64, length: u64) void {
        if (length >= old) return;
        if (length % size != 0) {
            if (self.blocks.get(@intCast(length / size))) |p| @memset(p[length % size ..], 0);
        }
        for ((length + size - 1) / size..(old + size - 1) / size) |i| self.release(allocator, @intCast(i));
    }
};

const Reservation = struct {
    allocator: Allocator,
    pages: *Pages,
    fresh: std.ArrayList(u32) = .empty,

    fn reserve(self: *Reservation, index: u32) !void {
        if (self.pages.blocks.contains(index)) return;
        try self.fresh.append(self.allocator, index);
        _ = try self.pages.add(self.allocator, index);
    }

    fn rollback(self: *Reservation) void {
        for (self.fresh.items) |i| self.pages.release(self.allocator, i);
    }

    fn deinit(self: *Reservation) void {
        self.fresh.deinit(self.allocator);
    }
};

/// Private 64 MiB device. A single ext2 group describes every block.
pub const Memory = struct {
    allocator: Allocator,
    pages: Pages = .{},
    bitmap: u32 = 0,
    exhausted: bool = false,

    /// Start with no allocated blocks.
    pub fn create(allocator: Allocator) !*Memory {
        const self = try allocator.create(Memory);
        self.* = .{ .allocator = allocator };
        return self;
    }

    /// Destroy an unpublished or unmounted device.
    pub fn destroy(self: *Memory) void {
        self.pages.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Expose a sector interface to the existing formatter and mount checks.
    pub fn device(self: *Memory) block.Device {
        return .{ .context = self, .sectors = capacity * sectors, .ops = &.{
            .read = read,
            .writer = .{ .write = write, .flush = flush },
        } };
    }

    fn read(ctx: *anyopaque, index: u64, dst: *Sector) block.Error!void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        self.pages.read(index * @sizeOf(Sector), dst);
    }

    fn write(ctx: *anyopaque, index: u64, src: *const Sector) block.Error!void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (self.bitmap != 0) return error.IoError;
        const id: u32 = @intCast(index / sectors);
        const p = self.pages.blocks.get(id) orelse init: {
            if (std.mem.allEqual(u8, src, 0)) return;
            break :init self.pages.add(self.allocator, id) catch {
                self.exhausted = true;
                return error.IoError;
            };
        };
        p[index % sectors * @sizeOf(Sector) ..][0..@sizeOf(Sector)].* = src.*;
    }

    fn flush(_: *anyopaque) block.Error!void {}

    /// Freeze the formatter interface once lwext4 locates the allocation map.
    pub fn seal(self: *Memory, count: u32, bitmap: u32) error{InvalidVolume}!void {
        if (count != capacity or bitmap == 0 or bitmap >= count or !self.pages.blocks.contains(bitmap))
            return error.InvalidVolume;
        self.bitmap = bitmap;
    }

    /// Reserve every new block before changing live data. The private
    /// index is rolled back on allocation failure, leaving the mount usable.
    pub fn commit(self: *Memory, head: ?*journal.Page, bitmap_page: ?*journal.Page) !void {
        var edit: Reservation = .{ .pages = &self.pages, .allocator = self.allocator };
        defer edit.deinit();
        errdefer edit.rollback();

        var page = head;
        const map = if (bitmap_page) |p| (if (p.dirty) &p.data else null) else null;
        while (page) |p| : (page = p.next) {
            if (!p.dirty) continue;
            if (map) |bits| {
                if (bits[p.index / 8] & (@as(u8, 1) << @intCast(p.index % 8)) == 0) continue;
            }
            try edit.reserve(p.index);
        }

        // Compare lwext4's old and new allocation maps before publishing
        // the new bitmap. Sparse truncation frees the indirect blocks too.
        if (map) |bits| {
            const old = self.pages.blocks.get(self.bitmap).?;
            for (old[0 .. capacity / 8], bits[0 .. capacity / 8], 0..) |before, after, i| {
                var freed = before & ~after;
                while (freed != 0) : (freed &= freed - 1)
                    self.pages.release(self.allocator, @intCast(i * 8 + @ctz(freed)));
            }
        }
        page = head;
        while (page) |p| : (page = p.next) {
            if (!p.dirty) continue;
            // A dirty data block might have been freed in this same edit.
            const dst = self.pages.blocks.get(p.index) orelse continue;
            dst.* = p.data;
        }
    }
};

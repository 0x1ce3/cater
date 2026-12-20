//! Layer 3 VirtIO-MMIO block driver for coherent, identity-addressed DMA.
//! Boot probes run on the BSP. Each volume exclusively owns one split queue
//! and serializes submission, polling and completion under its sleepable lock.
//! DMA pages stay pinned for the device lifetime, even after a timeout.

const std = @import("std");
const block = @import("device.zig");
const fdt = @import("../bus/fdt.zig");
const Cpu = @import("../../hal/hal.zig").Cpu;
const log = @import("../../ke/log.zig");
const time = @import("../../ke/time.zig");
const addr = @import("../../mm/addr.zig");
const frame = @import("../../mm/frame.zig");
const kernel_space = @import("../../mm/kernel_space.zig");

const Register = enum(u32) {
    magic = 0x00,
    version = 0x04,
    device_id = 0x08,
    features = 0x10,
    features_sel = 0x14,
    driver_features = 0x20,
    driver_features_sel = 0x24,
    page_size = 0x28,
    queue_sel = 0x30,
    queue_max = 0x34,
    queue_size = 0x38,
    queue_align = 0x3c,
    queue_pfn = 0x40,
    queue_ready = 0x44,
    notify = 0x50,
    interrupt_status = 0x60,
    interrupt_ack = 0x64,
    status = 0x70,
    desc_low = 0x80,
    desc_high = 0x84,
    avail_low = 0x90,
    avail_high = 0x94,
    used_low = 0xa0,
    used_high = 0xa4,
    config_generation = 0xfc,
    capacity_low = 0x100,
    capacity_high = 0x104,
};

const Registers = struct {
    base: addr.VirtAddr,

    fn read(self: Registers, reg: Register) u32 {
        const p: *volatile u32 = self.base.add(@backingInt(reg)).toPtr(u32);
        const value = p.*;
        Cpu.ioBarrier();
        return value;
    }

    fn write(self: Registers, reg: Register, value: u32) void {
        const p: *volatile u32 = self.base.add(@backingInt(reg)).toPtr(u32);
        p.* = value;
        Cpu.ioBarrier();
    }

    fn setAddress(self: Registers, low: Register, high: Register, pa: addr.PhysAddr) void {
        self.write(low, @truncate(pa.value));
        self.write(high, @truncate(pa.value >> 32));
    }
};

const queue_size = 8;
const feature_ro = 1 << 5;
const feature_flush = 1 << 9;
const feature_version_1 = 1; // Bit 32 in the high word.
const desc_next = 1;
const desc_write = 2;
const Op = enum(u32) { read = 0, write = 1, flush = 4 };
const Descriptor = extern struct { address: u64, len: u32, flags: u16, next: u16 };
const Header = extern struct { op: u32, reserved: u32 = 0, sector: u64 };
const Used = extern struct { id: u32, len: u32 };

// Legacy MMIO fixes the available ring after the descriptors and aligns
// the used ring to a guest page. Modern MMIO can use the same layout.
const Queue = extern struct {
    desc: [queue_size]Descriptor,
    avail_flags: u16,
    avail_idx: u16,
    avail: [queue_size]u16,
    used_flags: u16 align(addr.page_size),
    used_idx: u16,
    used: [queue_size]Used,
    header: Header,
    data: block.Sector,
    status: u8,
};

comptime {
    std.debug.assert(@offsetOf(Queue, "avail_flags") == 16 * queue_size);
    std.debug.assert(@offsetOf(Queue, "used_flags") == addr.page_size);
    std.debug.assert(@sizeOf(Queue) == 2 * addr.page_size);
}

/// Scans all enabled MMIO slots for a writable disk with cache flush support.
/// The read-only firmware disk, empty slots and other device types are skipped.
pub fn discover(dt: fdt.DeviceTree, allocator: std.mem.Allocator) ?block.Device {
    var cursor: ?c_int = null;
    while (dt.nextCompatible(cursor, "virtio,mmio")) |node| {
        cursor = node;
        const range = dt.readFirstReg(node) catch continue;
        if (range.size < 0x108 or !range.phys_base.isAligned(4)) continue;
        const regs = Registers{ .base = kernel_space.mapMmio(range.phys_base, 0x108) catch continue };
        if (regs.read(.magic) != 0x7472_6976 or regs.read(.device_id) != 2) continue;
        const version = regs.read(.version);
        if (version != 1 and version != 2) continue;
        const disk = allocator.create(Disk) catch return null;
        const dev = disk.start(regs, version == 2) catch |err| {
            allocator.destroy(disk);
            if (err != error.ReadOnly) log.warn(.block, "VirtIO probe failed ({s})", .{@errorName(err)});
            continue;
        };
        log.info(.block, "VirtIO block device (MMIO v{d}, {d} sectors)", .{ version, dev.sectors });
        return dev;
    }
    return null;
}

const Disk = struct {
    regs: Registers,
    phys: addr.PhysAddr,
    queue: *Queue,
    completed: u16 = 0,
    failed: bool = false,

    fn start(self: *Disk, regs: Registers, modern: bool) !block.Device {
        regs.write(.status, 0);
        const start_us = time.uptimeUs();
        while (regs.read(.status) != 0) {
            if (time.uptimeUs() -| start_us > 100_000) return error.ResetTimeout;
            Cpu.pause();
        }
        errdefer regs.write(.status, 0);
        regs.write(.status, 1); // ACKNOWLEDGE
        regs.write(.status, 3); // DRIVER
        regs.write(.features_sel, 0);
        const features = regs.read(.features);
        if (features & feature_ro != 0) return error.ReadOnly;
        if (features & feature_flush == 0) return error.Unsupported;
        regs.write(.driver_features_sel, 0);
        regs.write(.driver_features, feature_flush);
        if (modern) {
            regs.write(.features_sel, 1);
            if (regs.read(.features) & feature_version_1 == 0) return error.Unsupported;
            regs.write(.driver_features_sel, 1);
            regs.write(.driver_features, feature_version_1);
            regs.write(.status, 11); // FEATURES_OK
            if (regs.read(.status) & 8 == 0) return error.Unsupported;
        } else {
            regs.write(.page_size, addr.page_size);
        }

        const generation = if (modern) regs.read(.config_generation) else 0;
        const low = regs.read(.capacity_low);
        const sectors = low | (@as(u64, regs.read(.capacity_high)) << 32);
        if (sectors == 0 or (modern and generation != regs.read(.config_generation))) return error.InvalidCapacity;
        regs.write(.queue_sel, 0);
        if (regs.read(if (modern) .queue_ready else .queue_pfn) != 0 or regs.read(.queue_max) < queue_size)
            return error.QueueUnavailable;
        const phys = frame.allocPages(1) orelse return error.OutOfMemory;
        if (!modern and phys.toPfn() > std.math.maxInt(u32)) {
            frame.freePages(phys, 1);
            return error.InvalidAddress;
        }
        self.* = .{ .regs = regs, .phys = phys, .queue = phys.toPtr(Queue) };
        @memset(std.mem.asBytes(self.queue), 0);
        self.queue.avail_flags = 1; // NO_INTERRUPT, completions are polled.
        Cpu.ioBarrier();
        regs.write(.queue_size, queue_size);
        if (modern) {
            regs.setAddress(.desc_low, .desc_high, phys);
            regs.setAddress(.avail_low, .avail_high, phys.add(@offsetOf(Queue, "avail_flags")));
            regs.setAddress(.used_low, .used_high, phys.add(@offsetOf(Queue, "used_flags")));
            regs.write(.queue_ready, 1);
        } else {
            regs.write(.queue_align, addr.page_size);
            regs.write(.queue_pfn, @intCast(phys.toPfn()));
        }
        regs.write(.status, if (modern) 15 else 7); // DRIVER_OK
        return .{ .context = self, .sectors = sectors, .ops = &.{ .read = read, .write = write, .flush = flush } };
    }

    fn read(ctx: *anyopaque, lba: u64, dst: *block.Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        try self.request(.read, lba, null);
        dst.* = self.queue.data;
    }

    fn write(ctx: *anyopaque, lba: u64, src: *const block.Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        try self.request(.write, lba, src);
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        try self.request(.flush, 0, null);
    }

    fn request(self: *Disk, op: Op, lba: u64, src: ?*const block.Sector) block.Error!void {
        if (self.failed) return error.IoError;
        // A late DMA completion must never race a new request after timeout.
        errdefer self.failed = true;
        const q = self.queue;
        if (src) |data| q.data = data.*;
        q.header = .{ .op = @backingInt(op), .sector = lba };
        q.status = 0xff;
        q.desc[0] = .{
            .address = self.phys.add(@offsetOf(Queue, "header")).value,
            .len = @sizeOf(Header),
            .flags = desc_next,
            .next = if (op == .flush) 2 else 1,
        };
        q.desc[1] = .{
            .address = self.phys.add(@offsetOf(Queue, "data")).value,
            .len = @sizeOf(block.Sector),
            .flags = if (op == .read) desc_next | desc_write else desc_next,
            .next = 2,
        };
        q.desc[2] = .{
            .address = self.phys.add(@offsetOf(Queue, "status")).value,
            .len = 1,
            .flags = desc_write,
            .next = 0,
        };
        const slot = self.completed % queue_size;
        const expected = self.completed +% 1;
        q.avail[slot] = 0;
        Cpu.memoryBarrier();
        q.avail_idx = expected;
        Cpu.ioBarrier();
        self.regs.write(.notify, 0);

        const started = time.uptimeUs();
        const used_idx: *volatile u16 = &q.used_idx;
        while (used_idx.* == self.completed) {
            if (time.uptimeUs() -| started > 2_000_000) return error.IoError;
            Cpu.pause();
        }
        Cpu.memoryBarrier();
        const irq = self.regs.read(.interrupt_status);
        if (irq != 0) self.regs.write(.interrupt_ack, irq);
        const expected_len: u32 = if (op == .read) @sizeOf(block.Sector) + 1 else 1;
        if (used_idx.* != expected or q.used[slot].id != 0 or q.status != 0 or
            q.used[slot].len != expected_len) return error.IoError;
        self.completed = expected;
    }
};

//! Layer 3 VirtIO-MMIO block driver for coherent, identity-addressed DMA.
//! Boot probes run on the BSP. Each volume exclusively owns one split queue
//! and serializes submission, polling and completion under its sleepable lock.
//! DMA pages stay pinned for the device lifetime, even after a timeout.

const std = @import("std");
const block = @import("device.zig");
const bus = @import("../bus/virtio_mmio.zig");
const Cpu = @import("../../hal/hal.zig").Cpu;
const log = @import("../../ke/log.zig");
const time = @import("../../ke/time.zig");
const addr = @import("../../mm/addr.zig");
const frame = @import("../../mm/frame.zig");

const Registers = bus.Registers;
const queue_size = bus.queue_size;
const feature_ro = 1 << 5;
const feature_flush = 1 << 9;
const Op = enum(u32) { read = 0, write = 1, flush = 4 };
const Header = extern struct { op: u32, reserved: u32 = 0, sector: u64 };
const Payload = extern struct {
    header: Header,
    data: block.Sector,
    status: u8,
};
const Queue = bus.SplitQueue(Payload);

comptime {
    std.debug.assert(@offsetOf(Queue, "avail_flags") == 16 * queue_size);
    std.debug.assert(@offsetOf(Queue, "used_flags") == addr.page_size);
    std.debug.assert(@sizeOf(Queue) == 2 * addr.page_size);
}

/// Claims a writable disk with flush support. Ignore the read-only boot disk.
pub fn probe(regs: Registers, allocator: std.mem.Allocator) ?block.Device {
    const disk = allocator.create(Disk) catch return null;
    const dev = disk.start(regs) catch |err| {
        allocator.destroy(disk);
        if (err != error.ReadOnly) log.warn(.block, "VirtIO probe failed ({s})", .{@errorName(err)});
        return null;
    };
    log.info(.block, "VirtIO block device (MMIO v{d}, {d} sectors)", .{ regs.read(.version), dev.sectors });
    return dev;
}

const Disk = struct {
    regs: Registers,
    phys: addr.PhysAddr,
    queue: *Queue,
    completed: u16 = 0,
    failed: bool = false,

    fn start(self: *Disk, regs: Registers) !block.Device {
        errdefer regs.write(.status, 0);
        try regs.negotiate(feature_flush, feature_ro);
        const modern = regs.modern;
        const generation = if (modern) regs.read(.config_generation) else 0;
        const low = regs.read(.config_low);
        const sectors = low | (@as(u64, regs.read(.config_high)) << 32);
        if (sectors == 0 or (modern and generation != regs.read(.config_generation))) return error.InvalidCapacity;
        try regs.checkQueue(0);
        const phys = frame.allocPages(1) orelse return error.OutOfMemory;
        if (!modern and phys.toPfn() > std.math.maxInt(u32)) {
            frame.freePages(phys, 1);
            return error.InvalidAddress;
        }
        self.* = .{ .regs = regs, .phys = phys, .queue = phys.toPtr(Queue) };
        @memset(std.mem.asBytes(self.queue), 0);
        self.queue.avail_flags = 1; // NO_INTERRUPT, completions are polled.
        regs.attach(0, Queue, phys);
        regs.ready();
        return .{ .context = self, .sectors = sectors, .ops = &.{ .read = read, .write = write, .flush = flush } };
    }

    fn read(ctx: *anyopaque, lba: u64, dst: *block.Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        try self.request(.read, lba, null);
        dst.* = self.queue.payload.data;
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
        if (src) |data| q.payload.data = data.*;
        q.payload.header = .{ .op = @backingInt(op), .sector = lba };
        q.payload.status = 0xff;
        q.desc[0] = .{
            .address = self.phys.add(@offsetOf(Queue, "payload") + @offsetOf(Payload, "header")).value,
            .len = @sizeOf(Header),
            .flags = bus.desc_next,
            .next = if (op == .flush) 2 else 1,
        };
        q.desc[1] = .{
            .address = self.phys.add(@offsetOf(Queue, "payload") + @offsetOf(Payload, "data")).value,
            .len = @sizeOf(block.Sector),
            .flags = if (op == .read) bus.desc_next | bus.desc_write else bus.desc_next,
            .next = 2,
        };
        q.desc[2] = .{
            .address = self.phys.add(@offsetOf(Queue, "payload") + @offsetOf(Payload, "status")).value,
            .len = 1,
            .flags = bus.desc_write,
            .next = 0,
        };
        const slot = self.completed % queue_size;
        const expected = self.completed +% 1;
        q.publish(0);
        self.regs.write(.notify, 0);

        const started = time.uptimeUs();
        while (q.usedIndex() == self.completed) {
            if (time.uptimeUs() -| started > 2_000_000) return error.IoError;
            Cpu.pause();
        }
        self.regs.acknowledge();
        const expected_len: u32 = if (op == .read) @sizeOf(block.Sector) + 1 else 1;
        if (q.usedIndex() != expected or q.used[slot].id != 0 or q.payload.status != 0 or
            q.used[slot].len != expected_len) return error.IoError;
        self.completed = expected;
    }
};

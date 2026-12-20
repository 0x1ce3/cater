//! Layer 3 VirtIO entropy driver. The BSP negotiates one writable descriptor.
//! The entropy service serializes requests and completions. Queue pages stay
//! pinned even on invalid responses so a late DMA cannot corrupt freed RAM.

const std = @import("std");
const rng = @import("device.zig");
const bus = @import("../bus/virtio.zig");
const log = @import("../../ke/log.zig");
const addr = @import("../../mm/addr.zig");
const frame = @import("../../mm/frame.zig");

const Payload = [1024]u8;
const Queue = bus.SplitQueue(Payload);

comptime {
    std.debug.assert(@sizeOf(Queue) == 2 * addr.page_size);
}

/// Claim an interrupt-driven VirtIO entropy source with no device features.
pub fn probe(regs: bus.Registers, irq: ?u32, allocator: std.mem.Allocator) ?rng.Device {
    const source = allocator.create(Source) catch {
        regs.abandon();
        return null;
    };
    const dev = source.start(regs, irq) catch |err| {
        allocator.destroy(source);
        log.warn(.entropy, "VirtIO probe failed ({s})", .{@errorName(err)});
        return null;
    };
    log.info(.entropy, "VirtIO entropy ({s}, IRQ {d})", .{ regs.name(), dev.irq });
    return dev;
}

const Source = struct {
    regs: bus.Registers,
    queue: *Queue,
    completed: u16 = 0,

    fn start(self: *Source, transport: bus.Registers, irq_id: ?u32) !rng.Device {
        var regs = transport;
        errdefer regs.abandon();
        const irq = irq_id orelse return error.NoInterrupt;
        if (irq == 0 or irq >= 1024) return error.NoInterrupt;
        try regs.negotiate(0, 0);
        try regs.checkQueue(0);
        const phys = frame.allocPages(1) orelse return error.OutOfMemory;
        if (!regs.modern() and phys.toPfn() > std.math.maxInt(u32)) {
            frame.freePages(phys, 1);
            return error.InvalidAddress;
        }
        self.* = .{ .regs = regs, .queue = phys.toPtr(Queue) };
        @memset(std.mem.asBytes(self.queue), 0);
        self.queue.desc[0] = .{
            .address = phys.add(@offsetOf(Queue, "payload")).value,
            .len = @sizeOf(Payload),
            .flags = bus.desc_write,
            .next = 0,
        };
        regs.attach(0, Queue, phys);
        regs.ready();
        return .{ .context = self, .irq = irq, .ops = &.{
            .request = request,
            .collect = collect,
            .acknowledge = acknowledge,
        } };
    }

    fn request(ctx: *anyopaque) void {
        const self: *Source = @ptrCast(@alignCast(ctx));
        self.queue.publish(0);
        self.regs.notify(0);
    }

    fn collect(ctx: *anyopaque) rng.Error!?[]u8 {
        const self: *Source = @ptrCast(@alignCast(ctx));
        const index = self.queue.usedIndex();
        if (index == self.completed) return null;
        const entry = self.queue.used[self.completed % bus.queue_size];
        const len = try validate(self.completed, index, entry.id, entry.len);
        self.completed = index;
        return self.queue.payload[0..len];
    }

    fn acknowledge(ctx: *anyopaque) void {
        const self: *Source = @ptrCast(@alignCast(ctx));
        self.regs.acknowledge();
    }
};

fn validate(previous: u16, current: u16, id: u32, len: u32) rng.Error!usize {
    if (current != previous +% 1 or id != 0 or len == 0 or len > @sizeOf(Payload)) return error.IoError;
    return len;
}

test "entropy completions allow short responses and index wrap, reject stale or malformed results" {
    const t = std.testing;
    try t.expectEqual(1, try validate(0xffff, 0, 0, 1));
    try t.expectEqual(1024, try validate(4, 5, 0, 1024));
    try t.expectError(error.IoError, validate(3, 5, 0, 8));
    try t.expectError(error.IoError, validate(4, 4, 0, 8));
    try t.expectError(error.IoError, validate(4, 5, 1, 8));
    try t.expectError(error.IoError, validate(4, 5, 0, 0));
    try t.expectError(error.IoError, validate(4, 5, 0, 1025));
}

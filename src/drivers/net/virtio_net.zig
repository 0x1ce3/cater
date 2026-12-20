//! Layer 3 VirtIO-MMIO Ethernet driver for coherent, identity-addressed DMA.
//! The interface mutex serializes ring access. The PLIC handler only acks.
//! Never free or reuse pinned buffers after a device error or TX timeout.

const std = @import("std");
const net = @import("device.zig");
const bus = @import("../bus/virtio_mmio.zig");
const Cpu = @import("../../hal/hal.zig").Cpu;
const log = @import("../../ke/log.zig");
const time = @import("../../ke/time.zig");
const addr = @import("../../mm/addr.zig");
const frame = @import("../../mm/frame.zig");

const feature_mac = 1 << 5;
const rx_count = bus.queue_size / 2;
const Buffer = extern struct {
    header: [12]u8,
    packet: net.Frame,
};
const RxQueue = bus.SplitQueue([rx_count]Buffer);
const TxQueue = bus.SplitQueue(Buffer);
const Dma = extern struct {
    rx: RxQueue,
    tx: TxQueue,
};
const order = 3;

comptime {
    std.debug.assert(@sizeOf(Dma) <= addr.page_size << order);
    std.debug.assert(@offsetOf(Dma, "tx") % addr.page_size == 0);
}

/// Claims a single-queue-pair NIC with a device-provided MAC and FDT IRQ.
pub fn probe(regs: bus.Registers, allocator: std.mem.Allocator) ?net.Device {
    const nic = allocator.create(Nic) catch return null;
    const dev = nic.start(regs) catch |err| {
        allocator.destroy(nic);
        log.warn(.net, "VirtIO network probe failed ({s})", .{@errorName(err)});
        return null;
    };
    log.info(.net, "VirtIO Ethernet (MMIO v{d}, IRQ {d})", .{ regs.read(.version), dev.irq });
    return dev;
}

const Nic = struct {
    regs: bus.Registers,
    dma: *Dma,
    header_len: u32,
    rx_done: u16 = 0,
    tx_done: u16 = 0,
    failed: bool = false,

    fn start(self: *Nic, regs: bus.Registers) !net.Device {
        const irq = regs.irq orelse return error.NoInterrupt;
        if (irq == 0 or irq >= 1024) return error.NoInterrupt;
        errdefer regs.write(.status, 0);
        try regs.negotiate(feature_mac, 0);
        const generation = if (regs.modern) regs.read(.config_generation) else 0;
        var mac: net.Mac = undefined;
        // Config-space MAC is six bytes, independent of guest word order.
        for (&mac, 0..) |*byte, i| {
            const ptr: *const volatile u8 = regs.base.add(0x100 + i).toPtr(u8);
            byte.* = ptr.*;
        }
        Cpu.ioBarrier();
        if ((regs.modern and generation != regs.read(.config_generation)) or
            mac[0] & 1 != 0 or std.mem.allEqual(u8, &mac, 0)) return error.InvalidMac;
        try regs.checkQueue(0);
        try regs.checkQueue(1);
        const phys = frame.allocPages(order) orelse return error.OutOfMemory;
        const tx_phys = phys.add(@offsetOf(Dma, "tx"));
        if (!regs.modern and tx_phys.toPfn() > std.math.maxInt(u32)) {
            frame.freePages(phys, order);
            return error.InvalidAddress;
        }

        // No checksum offload, segmentation or merged buffers. Legacy headers
        // omit num_buffers. Keep headers in separate descriptors for v1.
        const header_len: u32 = if (regs.modern) 12 else 10;
        const dma = phys.toPtr(Dma);
        self.* = .{ .regs = regs, .dma = dma, .header_len = header_len };
        @memset(std.mem.asBytes(dma), 0);
        for (0..rx_count) |i| {
            const head: u16 = @intCast(i * 2);
            const buf = phys.add(@offsetOf(RxQueue, "payload") + i * @sizeOf(Buffer));
            dma.rx.desc[head] = .{
                .address = buf.value,
                .len = header_len,
                .flags = bus.desc_next | bus.desc_write,
                .next = head + 1,
            };
            dma.rx.desc[head + 1] = .{
                .address = buf.add(@offsetOf(Buffer, "packet")).value,
                .len = @sizeOf(net.Frame),
                .flags = bus.desc_write,
                .next = 0,
            };
            dma.rx.publish(head);
        }
        const tx_buf = tx_phys.add(@offsetOf(TxQueue, "payload"));
        dma.tx.avail_flags = 1; // Poll TX only. RX interrupts remain enabled.
        dma.tx.desc[0] = .{ .address = tx_buf.value, .len = header_len, .flags = bus.desc_next, .next = 1 };
        dma.tx.desc[1] = .{ .address = tx_buf.add(@offsetOf(Buffer, "packet")).value, .len = 0, .flags = 0, .next = 0 };
        regs.attach(0, RxQueue, phys);
        regs.attach(1, TxQueue, tx_phys);
        regs.ready();
        regs.write(.notify, 0);
        return .{ .context = self, .mac = mac, .irq = irq, .ops = &.{
            .acknowledge = acknowledge,
            .receive = receive,
            .send = send,
        } };
    }

    fn acknowledge(ctx: *anyopaque) void {
        const self: *Nic = @ptrCast(@alignCast(ctx));
        self.regs.acknowledge();
    }

    fn receive(ctx: *anyopaque, dst: *net.Frame) net.Error!?usize {
        const self: *Nic = @ptrCast(@alignCast(ctx));
        if (self.failed) return error.IoError;
        errdefer self.failed = true;
        const q = &self.dma.rx;
        const count = q.usedIndex() -% self.rx_done;
        if (count == 0) return null;
        if (count > rx_count) return error.IoError;
        const used = q.used[self.rx_done % bus.queue_size];
        if (used.id >= bus.queue_size or used.id & 1 != 0 or
            used.len < self.header_len or used.len > self.header_len + dst.len) return error.IoError;
        const buffer = &q.payload[used.id / 2];
        const n = used.len - self.header_len;
        // Ignore packets requesting an unnegotiated offload.
        const valid = buffer.header[0] == 0 and buffer.header[1] == 0;
        if (valid) @memcpy(dst[0..n], buffer.packet[0..n]);
        self.rx_done +%= 1;
        q.publish(@intCast(used.id));
        self.regs.write(.notify, 0);
        return if (valid) n else 0;
    }

    fn send(ctx: *anyopaque, packet: []const u8) net.Error!void {
        const self: *Nic = @ptrCast(@alignCast(ctx));
        if (self.failed) return error.IoError;
        errdefer self.failed = true;
        const q = &self.dma.tx;
        @memcpy(q.payload.packet[0..packet.len], packet);
        q.desc[1].len = @intCast(packet.len);
        q.publish(0);
        self.regs.write(.notify, 1);

        const started = time.uptimeUs();
        while (q.usedIndex() == self.tx_done) {
            if (time.uptimeUs() -| started > 100_000) return error.IoError;
            Cpu.pause();
        }
        const used = q.used[self.tx_done % bus.queue_size];
        self.tx_done +%= 1;
        // Some legacy devices report the transmitted length for read-only TX.
        if (q.usedIndex() != self.tx_done or used.id != 0 or
            (self.regs.modern and used.len != 0)) return error.IoError;
    }
};

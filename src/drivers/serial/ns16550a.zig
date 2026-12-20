//! MMIO NS16550A UART driver discovered dynamically via Flattened Device Tree.
//!
//! Implements `serial.SerialDevice` and supports runtime virtual base remapping
//! when Cater switches from Limine's boot page tables to its own kernel MMIO
//! mapping in Milestone 4.

const io_wait = @import("../../ke/sync/io_wait.zig");
const addr = @import("../../mm/addr.zig");
const serial = @import("serial.zig");
const ring_buffer = @import("../../lib/ring_buffer.zig");
const spinlock = @import("../../ke/sync/spinlock.zig");
const wait_queue = @import("../../ke/sync/wait_queue.zig");

const reg_rbr_thr: usize = 0; // Receiver Buffer (R) / Transmitter Holding (W)
const reg_ier: usize = 1; // Interrupt Enable
const reg_fcr: usize = 2; // FIFO Control
const reg_lcr: usize = 3; // Line Control
const reg_lsr: usize = 5; // Line Status

const ier_rx_data_avail: u8 = 1 << 0;
const lsr_data_ready: u8 = 1 << 0;
const lsr_tx_empty: u8 = 1 << 5;

/// NS16550A MMIO serial controller instance with interrupt-driven RX buffering.
pub const Ns16550a = struct {
    phys_base: addr.PhysAddr = addr.PhysAddr.fromInt(0),
    virt_base: usize = 0,
    mmio_size: u64 = 0,
    irq_num: ?u32 = null,
    discovered: bool = false,
    initialized: bool = false,
    /// Rank-4 lock (< scheduler_rq) protecting RX ring and waiter queue.
    rx_lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.ipc_channel),
    rx_ring: ring_buffer.RingBuffer(u8, 1024) = .{},
    rx_waiters: wait_queue.WaitQueue = .{},

    /// Records the discovered FDT physical MMIO region without touching hardware before MMU mapping.
    pub fn discover(phys_base: addr.PhysAddr, mmio_size: u64, irq_num: ?u32) Ns16550a {
        return .{
            .phys_base = phys_base,
            .virt_base = 0,
            .mmio_size = mmio_size,
            .irq_num = irq_num,
            .discovered = true,
            .initialized = false,
        };
    }

    /// Activates hardware UART registers at mapped kernel virtual base `virt`.
    pub fn activateMmio(self: *Ns16550a, virt: addr.VirtAddr) void {
        self.virt_base = @intCast(virt.value);
        self.initialized = true;
        // Configure 8N1 mode and enable/reset FIFOs while leaving TX/RX interrupts masked until configured.
        self.writeReg(reg_ier, 0x00);
        self.writeReg(reg_lcr, 0x03);
        self.writeReg(reg_fcr, 0x07);
    }

    /// Returns a `serial.SerialDevice` VTable handle backed by this UART instance.
    pub fn asSerialDevice(self: *Ns16550a) serial.SerialDevice {
        return .{
            .ctx = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    /// Transmits a single byte after waiting for the Transmitter Holding Register to become empty.
    pub fn putByte(self: *const Ns16550a, byte: u8) void {
        if (!self.initialized) return;
        while ((self.readReg(reg_lsr) & lsr_tx_empty) == 0) {
            asm volatile ("" ::: .{ .memory = true });
        }
        self.writeReg(reg_rbr_thr, byte);
    }

    /// Enables Receiver Data Available interrupts (`IER.ERBFI`) on this UART.
    pub fn enableRxInterrupt(self: *Ns16550a) void {
        if (!self.initialized) return;
        self.writeReg(reg_ier, ier_rx_data_avail);
    }

    /// Top-half PLIC interrupt handler draining hardware RX FIFO into `rx_ring` and waking readers.
    pub fn handleIrq(self: *Ns16550a) void {
        if (!self.initialized) return;
        const guard = self.rx_lock.lock();
        var got_any = false;
        while (self.getByte()) |b| {
            self.rx_ring.pushOverwrite(b);
            got_any = true;
        }
        if (got_any) {
            _ = self.rx_waiters.wakeAll();
        }
        self.rx_lock.unlock(guard);
        if (got_any) io_wait.notify(self);
    }

    /// Tests both buffered and pre-interrupt RX data without consuming a byte.
    pub fn readable(self: *Ns16550a) bool {
        const guard = self.rx_lock.lock();
        defer self.rx_lock.unlock(guard);
        return !self.rx_ring.isEmpty() or (self.initialized and self.readReg(reg_lsr) & lsr_data_ready != 0);
    }

    /// Non-blocking pop of a single received byte from the interrupt-fed ring buffer.
    pub fn tryReadByte(self: *Ns16550a) ?u8 {
        const guard = self.rx_lock.lock();
        defer self.rx_lock.unlock(guard);
        if (self.rx_ring.pop()) |b| return b;
        // Fallback poll in case a byte arrived before PLIC dispatch.
        return self.getByte();
    }

    /// Blocks the calling thread cleanly on `rx_waiters` until at least one RX byte arrives.
    pub fn readByteBlocking(self: *Ns16550a) u8 {
        while (true) {
            const guard = self.rx_lock.lock();
            if (self.rx_ring.pop()) |b| {
                self.rx_lock.unlock(guard);
                return b;
            }
            if (self.getByte()) |b| {
                self.rx_lock.unlock(guard);
                return b;
            }
            self.rx_waiters.sleepLocked(&self.rx_lock, guard);
        }
    }

    /// Reads one byte from the receiver FIFO if data is ready, or returns `null`.
    pub fn getByte(self: *const Ns16550a) ?u8 {
        if (!self.initialized) return null;
        if ((self.readReg(reg_lsr) & lsr_data_ready) == 0) return null;
        return self.readReg(reg_rbr_thr);
    }

    inline fn readReg(self: *const Ns16550a, offset: usize) u8 {
        const ptr: *const volatile u8 = @ptrFromInt(self.virt_base + offset);
        return ptr.*;
    }

    inline fn writeReg(self: *const Ns16550a, offset: usize, val: u8) void {
        const ptr: *volatile u8 = @ptrFromInt(self.virt_base + offset);
        ptr.* = val;
    }

    const vtable = serial.SerialDevice.VTable{
        .writeByte = writeByteThunk,
        .readByte = readByteThunk,
    };

    fn writeByteThunk(ctx: *anyopaque, byte: u8) void {
        const self: *Ns16550a = @ptrCast(@alignCast(ctx));
        self.putByte(byte);
    }

    fn readByteThunk(ctx: *anyopaque) ?u8 {
        const self: *Ns16550a = @ptrCast(@alignCast(ctx));
        return self.getByte();
    }
};

/// Global primary UART singleton populated by platform FDT discovery.
pub var primary: Ns16550a = .{};

/// Static sink adapter suitable for passing directly to `ke.log.setSerialSink`.
pub fn primaryWriteByte(byte: u8) void {
    primary.putByte(byte);
}

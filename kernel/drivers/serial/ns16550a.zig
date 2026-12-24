//! Layer 3 NS16550A UART for firmware MMIO and detected PC serial ports.
//!
//! Implements `serial.SerialDevice` and supports runtime virtual base remapping
//! when Cater switches from Limine's boot page tables to its own kernel MMIO
//! mapping. The interrupt controller routes RX to a single hart. The interrupt caller owns
//! the input consumer and the driver never calls it with a lock held.

const Port = @import("../../hal/hal.zig").Port;
const addr = @import("../../memory/addr.zig");
const serial = @import("serial.zig");

const reg_rbr_thr: usize = 0; // Receiver Buffer (R) / Transmitter Holding (W)
const reg_ier: usize = 1; // Interrupt Enable
const reg_fcr: usize = 2; // FIFO Control
const reg_iir: usize = 2; // Interrupt identification shares the FIFO control offset.
const reg_dw_usr: usize = 0x1f; // Reading USR acknowledges DesignWare busy detection.
const reg_lcr: usize = 3; // Line Control
const reg_lsr: usize = 5; // Line Status

const ier_rx_data_avail: u8 = 1 << 0;
const lsr_data_ready: u8 = 1 << 0;
const lsr_tx_empty: u8 = 1 << 5;

/// NS16550A MMIO serial controller instance with interrupt-driven RX.
pub const Ns16550a = struct {
    phys_base: addr.PhysAddr = addr.PhysAddr.fromInt(0),
    virt_base: usize = 0,
    designware: bool = false,
    io_port: ?u16 = null,
    mmio_size: u64 = 0,
    irq_num: ?u32 = null,
    discovered: bool = false,
    initialized: bool = false,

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

    /// Probe the scratch register before changing any line settings.
    pub fn probePort(base: u16, irq: u32) ?Ns16550a {
        const scratch = base + 7;
        const saved = Port.read(u8, scratch);
        defer Port.write(u8, scratch, saved);
        for ([_]u8{ 0x55, 0xaa }) |value| {
            Port.write(u8, scratch, value);
            if (Port.read(u8, scratch) != value) return null;
        }
        var self = Ns16550a{ .io_port = base, .irq_num = irq, .discovered = true, .initialized = true };
        self.writeReg(reg_lcr, 3);
        self.writeReg(reg_ier, 0);
        self.writeReg(reg_lcr, 0x83);
        self.writeReg(0, 1);
        self.writeReg(1, 0);
        self.writeReg(reg_lcr, 3);
        self.writeReg(reg_fcr, 7);
        self.writeReg(4, 0x0b); // OUT2 connects the UART to the ISA interrupt line.
        return self;
    }

    /// Activates hardware UART registers at mapped kernel virtual base `virt`.
    pub fn activateMmio(self: *Ns16550a, virt: addr.VirtAddr) void {
        self.virt_base = @intCast(virt.value);
        self.initialized = true;
        self.writeReg(reg_ier, 0x00);
        // The firmware console may still be transmitting. An LCR write while
        // BUSY raises a level interrupt even with all IER sources masked.
        if (self.designware) {
            _ = self.readReg(reg_dw_usr);
            return;
        }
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

    /// Reads one byte from the receiver FIFO if data is ready, or returns `null`.
    pub fn getByte(self: *const Ns16550a) ?u8 {
        if (!self.initialized) return null;
        if (self.designware and self.readReg(reg_iir) & 0xf == 7) _ = self.readReg(reg_dw_usr);
        if ((self.readReg(reg_lsr) & lsr_data_ready) == 0) return null;
        return self.readReg(reg_rbr_thr);
    }

    inline fn readReg(self: *const Ns16550a, offset: usize) u8 {
        if (Port != void) {
            if (self.io_port) |base| return Port.read(u8, base + @as(u16, @intCast(offset)));
        }
        if (self.designware) {
            const base: [*]const volatile u32 = @ptrFromInt(self.virt_base);
            return @truncate(base[offset]);
        }
        const ptr: *const volatile u8 = @ptrFromInt(self.virt_base + offset);
        return ptr.*;
    }

    inline fn writeReg(self: *const Ns16550a, offset: usize, val: u8) void {
        if (Port != void) {
            if (self.io_port) |base| return Port.write(u8, base + @as(u16, @intCast(offset)), val);
        }
        if (self.designware) {
            const base: [*]volatile u32 = @ptrFromInt(self.virt_base);
            base[offset] = val;
            return;
        }
        const ptr: *volatile u8 = @ptrFromInt(self.virt_base + offset);
        ptr.* = val;
    }

    const vtable = serial.SerialDevice.VTable{
        .enableRx = enableRxThunk,
        .writeByte = writeByteThunk,
        .readByte = readByteThunk,
    };

    fn enableRxThunk(ctx: *anyopaque) void {
        const self: *Ns16550a = @ptrCast(@alignCast(ctx));
        self.enableRxInterrupt();
    }

    fn writeByteThunk(ctx: *anyopaque, byte: u8) void {
        const self: *Ns16550a = @ptrCast(@alignCast(ctx));
        self.putByte(byte);
    }

    fn readByteThunk(ctx: *anyopaque) ?u8 {
        const self: *Ns16550a = @ptrCast(@alignCast(ctx));
        return self.getByte();
    }
};

//! Platform-independent Serial console driver VTable interface.
//!
//! Allows the kernel logger and future TTY subsystem to operate over any
//! dynamically discovered serial controller (NS16550A, PL011, SBI console)
//! without compile-time board coupling.

/// Runtime VTable interface implemented by character serial drivers.
pub const SerialDevice = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    /// Driver operations. The boot CPU installs receive interrupts once.
    pub const VTable = struct {
        enableRx: *const fn (ctx: *anyopaque) void,
        writeByte: *const fn (ctx: *anyopaque, byte: u8) void,
        readByte: *const fn (ctx: *anyopaque) ?u8,
    };

    /// Enable UART receive notification on the controller's target CPU.
    pub fn enableRx(self: SerialDevice) void {
        self.vtable.enableRx(self.ctx);
    }

    /// Transmits a single byte synchronously.
    pub inline fn writeByte(self: SerialDevice, byte: u8) void {
        self.vtable.writeByte(self.ctx, byte);
    }

    /// Attempts a non-blocking read of a single byte.
    pub inline fn readByte(self: SerialDevice) ?u8 {
        return self.vtable.readByte(self.ctx);
    }
};

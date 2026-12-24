//! Layer 3 entropy device contract. The owner serializes all operations.
//! A completed buffer belongs to the caller until the next request.

/// A device failure invalidates the stream for the lifetime of the boot.
pub const Error = error{IoError};

/// A single outstanding transfer with interrupt notification.
pub const Device = struct {
    context: *anyopaque,
    irq: u32,
    ops: *const Ops,

    /// All requests borrow the same pinned storage.
    pub const Ops = struct {
        request: *const fn (*anyopaque) void,
        collect: *const fn (*anyopaque) Error!?[]u8,
        acknowledge: *const fn (*anyopaque) void,
    };

    /// Transfer ownership of the empty buffer to the device.
    pub fn request(self: Device) void {
        self.ops.request(self.context);
    }

    /// Return only bytes actually written, or null while DMA is pending.
    pub fn collect(self: Device) Error!?[]u8 {
        return self.ops.collect(self.context);
    }

    /// Deassert the interrupt without consuming any data.
    pub fn acknowledge(self: Device) void {
        self.ops.acknowledge(self.context);
    }
};

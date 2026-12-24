//! Layer 3 synchronous block I/O. One filesystem owns each device and
//! serializes requests in thread context. Buffers are borrowed until return.

/// One logical sector on the block interface.
pub const Sector = [512]u8;

/// A failed transfer, including out-of-range sectors and unhealthy media.
pub const Error = error{IoError};

/// Storage with explicit durability barriers and an immutable access mode.
pub const Device = struct {
    context: *anyopaque,
    sectors: u64,
    ops: *const Ops,

    /// Drivers must finish DMA into private buffers before returning success.
    pub const Ops = struct {
        read: *const fn (*anyopaque, u64, *Sector) Error!void,
        writer: ?struct {
            write: *const fn (*anyopaque, u64, *const Sector) Error!void,
            flush: *const fn (*anyopaque) Error!void,
        } = null,
    };

    /// A read-only view cannot dispatch a write, even to a writable backing disk.
    pub fn readOnly(self: Device) bool {
        return self.ops.writer == null;
    }

    /// Reads one sector, rejecting invalid offsets before driver dispatch.
    pub fn read(self: Device, lba: u64, dst: *Sector) Error!void {
        if (lba >= self.sectors) return error.IoError;
        try self.ops.read(self.context, lba, dst);
    }

    /// Writes one sector in the device's advertised capacity.
    pub fn write(self: Device, lba: u64, src: *const Sector) Error!void {
        if (lba >= self.sectors) return error.IoError;
        const writer = self.ops.writer orelse return error.IoError;
        try writer.write(self.context, lba, src);
    }

    /// Completes pending writes through the device's volatile cache.
    pub fn flush(self: Device) Error!void {
        if (self.ops.writer) |writer| try writer.flush(self.context);
    }
};

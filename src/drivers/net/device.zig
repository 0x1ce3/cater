//! Layer 3 Ethernet device contract. A single interface serializes RX and
//! TX in thread context. Only interrupt acknowledgement may run concurrently.

/// Unicast Ethernet hardware address in wire order.
pub const Mac = [6]u8;
/// Untagged Ethernet frame with a 1500-byte payload and no FCS.
pub const Frame = [1514]u8;
/// A hardware failure stops I/O for the lifetime of this interface.
pub const Error = error{IoError};

/// Exclusive ownership of a boot-time network interface.
pub const Device = struct {
    context: *anyopaque,
    mac: Mac,
    irq: u32,
    ops: *const Ops,

    /// All packet buffers are borrowed until the method returns.
    pub const Ops = struct {
        acknowledge: *const fn (*anyopaque) void,
        receive: *const fn (*anyopaque, *Frame) Error!?usize,
        send: *const fn (*anyopaque, []const u8) Error!void,
    };

    /// Deasserts the interrupt without touching packet data.
    pub fn acknowledge(self: Device) void {
        self.ops.acknowledge(self.context);
    }

    /// Copies a completed frame or returns null when the ring is empty.
    pub fn receive(self: Device, dst: *Frame) Error!?usize {
        return self.ops.receive(self.context, dst);
    }

    /// Submits a complete frame and waits for the device to release it.
    pub fn send(self: Device, packet: []const u8) Error!void {
        if (packet.len < 14 or packet.len > @sizeOf(Frame)) return error.IoError;
        try self.ops.send(self.context, packet);
    }
};

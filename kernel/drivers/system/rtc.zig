//! Layer 3 read-only hardware clock interface. The caller serializes reads
//! across CPUs so a latched register pair always belongs to one sample.

/// Platform clock discovered during boot. The backing registers stay mapped.
pub const Device = struct {
    context: *anyopaque,
    sample: *const fn (*anyopaque) u64,

    /// Return unsigned nanoseconds since the Unix epoch.
    pub fn readNs(self: Device) u64 {
        return self.sample(self.context);
    }
};

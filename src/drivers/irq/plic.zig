//! Layer 3 PLIC delivery for validated supervisor contexts. Only the
//! target hart changes its enables, with local interrupts masked. The
//! controller owns each claim until the driver completes that source.

/// PLIC register operations shared by the platform driver and host model.
pub fn Plic(comptime Registers: type) type {
    return struct {
        const Self = @This();
        regs: Registers,
        sources: u16,

        fn context(index: usize) usize {
            return 0x20_0000 + index * 0x1000;
        }

        fn word(index: usize, id: u32) usize {
            return 0x2000 + index * 0x80 + (id / 32) * 4;
        }

        /// Discard stale firmware enables before accepting any priority.
        pub fn initHart(self: Self, index: u16) void {
            var id: u32 = 0;
            while (id <= self.sources) : (id += 32) self.regs.write(word(index, id), 0);
            self.regs.write(context(index), 0);
        }

        /// Set one priority and one bit in the current context.
        pub fn enable(self: Self, index: u16, id: u32, priority: u32) void {
            self.regs.write(4 * id, priority);
            const offset = word(index, id);
            self.regs.write(offset, self.regs.read(offset) | (@as(u32, 1) << @truncate(id)));
        }

        /// Mask one line without changing its priority.
        pub fn disable(self: Self, index: u16, id: u32) void {
            const offset = word(index, id);
            self.regs.write(offset, self.regs.read(offset) & ~(@as(u32, 1) << @truncate(id)));
        }

        /// Claim the highest priority pending wire.
        pub fn claim(self: Self, index: u16) ?u32 {
            const id = self.regs.read(context(index) + 4);
            return if (id == 0) null else id;
        }

        /// Let the gateway deliver a new interrupt for this identity.
        pub fn complete(self: Self, index: u16, id: u32) void {
            self.regs.write(context(index) + 4, id);
        }
    };
}

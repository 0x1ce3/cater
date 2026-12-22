//! Layer 3 APLIC supervisor domain. The BSP initializes the domain once.
//! Each hart owns its local interrupt file or delivery context. This
//! driver accepts only high-level wires selected by device tree routing.

const domain_ie: u32 = 1 << 8;
const domain_msi: u32 = 1 << 2;
const set_ip_le = 0x2000;
const set_ie = 0x1edc;
const clear_ie = 0x1fdc;
const level_high = 6;

/// APLIC delivery using the selected MMIO access and local IMSIC primitives.
pub fn Aplic(comptime Registers: type, comptime File: type) type {
    return struct {
        const Self = @This();
        regs: Registers,
        sources: u16,
        identities: u16,

        fn context(index: usize) usize {
            return 0x4000 + index * 32;
        }

        /// Mask inherited sources and select the firmware-described mode.
        /// Firmware controls the MSI address registers in the parent domain.
        pub fn init(self: Self) !void {
            const mode: u32 = if (self.identities == 0) 0 else domain_msi;
            self.regs.write(0, mode);
            if (self.regs.read(0) & (domain_ie | domain_msi | 1) != mode) return error.UnsupportedDelivery;
            for (1..@as(usize, self.sources) + 1) |id| {
                self.regs.write(clear_ie, @intCast(id));
                self.regs.write(4 * id, 0);
            }
            self.regs.write(0, mode | domain_ie);
            if (self.regs.read(0) & (domain_ie | domain_msi | 1) != mode | domain_ie) return error.UnsupportedDelivery;
        }

        /// Set up exactly the local destination. IMSIC mode has no IDCs.
        pub fn initHart(self: Self, index: u16) void {
            if (self.identities != 0) return File.init(self.identities);
            const base = context(index);
            self.regs.write(base + 4, 0);
            self.regs.write(base + 8, 0);
            self.regs.write(base, 1);
        }

        /// Identity-map one wire to an IMSIC interrupt or use an IDC priority.
        pub fn enable(self: Self, index: u16, id: u32, priority: u32) void {
            const message = self.identities != 0;
            if (message) {
                File.setEnabled(id, true);
                if (id > self.sources) return;
            }
            self.regs.write(4 * id, level_high);
            const destination = (@as(u32, index) << 18) | (if (message) id else priority);
            self.regs.write(0x3000 + id * 4, destination);
            self.regs.write(set_ie, id);
            if (message) self.regs.write(set_ip_le, id);
        }

        /// Stop upstream delivery before masking a local identity.
        pub fn disable(self: Self, _: u16, id: u32) void {
            if (id <= self.sources) self.regs.write(clear_ie, id);
            if (self.identities != 0) File.setEnabled(id, false);
        }

        /// A read of CLAIMI consumes the current direct interrupt.
        pub fn claim(self: Self, index: u16) ?u32 {
            if (self.identities != 0) return File.claim();
            const id = (self.regs.read(context(index) + 0x1c) >> 16) & 0x3ff;
            return if (id == 0) null else id;
        }

        /// A level can stay asserted across an MSI. Resample it after
        /// every sharing device has acknowledged its queue.
        pub fn complete(self: Self, _: u16, id: u32) void {
            if (self.identities != 0 and id <= self.sources) self.regs.write(set_ip_le, id);
        }
    };
}

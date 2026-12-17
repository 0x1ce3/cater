//! SiFive Test / Finisher MMIO poweroff & QEMU self-test exit driver.
//!
//! Discovered dynamically via Flattened Device Tree (`sifive,test1` or
//! `sifive,test0`). Allows deterministic QEMU pass (`0x5555` -> exit 0) and
//! fail (`(code << 16) | 0x3333` -> non-zero exit) signaling, falling back to
//! `hal.Power.shutdown` if the device is absent.

const addr = @import("../../mm/addr.zig");
const hal = @import("../../hal/hal.zig");

const finisher_pass: u32 = 0x5555;
const finisher_fail: u32 = 0x3333;

/// SiFive Test MMIO device state.
pub const SifiveTest = struct {
    phys_base: addr.PhysAddr = addr.PhysAddr.fromInt(0),
    virt_base: usize = 0,
    mmio_size: u64 = 0,
    discovered: bool = false,
    initialized: bool = false,

    /// Records the discovered FDT physical MMIO region without accessing registers before MMU mapping.
    pub fn discover(phys_base: addr.PhysAddr, mmio_size: u64) SifiveTest {
        return .{
            .phys_base = phys_base,
            .virt_base = 0,
            .mmio_size = mmio_size,
            .discovered = true,
            .initialized = false,
        };
    }

    /// Activates the finisher register at its mapped kernel MMIO virtual base address.
    pub fn activateMmio(self: *SifiveTest, virt: addr.VirtAddr) void {
        self.virt_base = @intCast(virt.value);
        self.initialized = true;
    }

    /// Signals clean shutdown / test pass (QEMU exits with status code `0`).
    pub fn passExit(self: *const SifiveTest) noreturn {
        if (self.initialized) {
            const ptr: *volatile u32 = @ptrFromInt(self.virt_base);
            ptr.* = finisher_pass;
        }
        hal.Power.shutdown(false);
    }

    /// Signals failure with non-zero exit `code` (QEMU exits non-zero).
    pub fn failExit(self: *const SifiveTest, code: u16) noreturn {
        if (self.initialized) {
            const safe_code: u32 = if (code == 0) 1 else code;
            const ptr: *volatile u32 = @ptrFromInt(self.virt_base);
            ptr.* = (safe_code << 16) | finisher_fail;
        }
        hal.Power.shutdown(true);
    }
};

/// Global primary SiFive Test device singleton discovered via FDT.
pub var primary: SifiveTest = .{};

/// Static fail-exit callback compatible with `ke.panic.setFailShutdownHook`.
pub fn failExitCallback(code: u16) noreturn {
    primary.failExit(code);
}

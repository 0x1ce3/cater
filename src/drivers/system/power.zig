//! Layer 3 shutdown dispatch. The BSP installs the ACPI control port once
//! before enabling interrupts or bringing up APs. Panic may bypass locks.

const hal = @import("../../hal/hal.zig");
const finisher = @import("sifive_test.zig");

const Control = struct { port: u16, sleep_type: u3 };
var control: ?Control = null;

/// Install the validated S5 command for the PC power management block.
pub fn install(port: u16, sleep_type: u3) void {
    control = .{ .port = port, .sleep_type = sleep_type };
}

fn powerOff() void {
    if (hal.Port != void) {
        if (control) |s5| {
            hal.Cpu.disableIrq();
            const existing = hal.Port.read(u16, s5.port);
            const value = (existing & 0x03ff) | (@as(u16, s5.sleep_type) << 10) | (1 << 13);
            hal.Port.write(u16, s5.port, value);
        }
    }
}

/// Complete a clean shutdown after flushing the test or shell report.
pub fn passExit() noreturn {
    powerOff();
    finisher.primary.passExit();
}

/// Terminate a failed run. The serial report carries status on ACPI and PSCI.
pub fn failExit(code: u16) noreturn {
    powerOff();
    finisher.primary.failExit(code);
}

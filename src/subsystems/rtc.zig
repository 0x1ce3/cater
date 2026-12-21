//! Layer 3 hardware clock service. A rank-3 lock protects the device and
//! latched reads. Calendar conversion and user access run after unlock.

const Device = @import("../drivers/system/rtc.zig").Device;
const IrqSpinLock = @import("../ke/sync/spinlock.zig").IrqSpinLock;

var lock = IrqSpinLock.init(.object_handle);
var source: ?Device = null;

/// Register the platform clock on the BSP and return a calibration sample.
pub fn start(device: Device) u64 {
    const guard = lock.lock();
    defer lock.unlock(guard);
    source = device;
    return device.readNs();
}

/// Test device availability when registering devfs nodes.
pub fn present() bool {
    const guard = lock.lock();
    defer lock.unlock(guard);
    return source != null;
}

/// Read the current hardware value, independent of the boot-time calibration.
pub fn sample() ?u64 {
    const guard = lock.lock();
    defer lock.unlock(guard);
    return (source orelse return null).readNs();
}

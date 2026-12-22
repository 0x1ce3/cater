//! Layer 0 RISC-V supervisor interrupt file. One file belongs to each
//! hart. Call only after firmware advertises Ssaia and supervisor IMSICs.
//! Indirect register sequences run with local interrupts disabled.

const csr = @import("csr.zig");

const delivery = 0x70;
const threshold = 0x72;
const pending = 0x80;
const enabled = 0xc0;

fn select(index: usize) usize {
    return asm volatile ("csrrw %[old], 0x150, %[index]"
        : [old] "=r" (-> usize),
        : [index] "r" (index),
        : .{ .memory = true });
}

fn write(index: usize, value: usize) void {
    _ = select(index);
    asm volatile ("csrw 0x151, %[value]"
        :
        : [value] "r" (value),
        : .{ .memory = true });
}

/// Reset this hart's pending and enabled bits before accepting any MSIs.
/// On RV64 each even selector spans two consecutive 32-bit words.
pub fn init(last_id: u32) void {
    const old = select(delivery);
    defer _ = select(old);
    write(delivery, 0);
    var group: usize = 0;
    while (group <= last_id / 64) : (group += 1) {
        write(enabled + 2 * group, 0);
        write(pending + 2 * group, 0);
    }
    write(threshold, 0);
    write(delivery, 1);
}

/// Change one local identity without disturbing other enabled sources.
pub fn setEnabled(id: u32, on: bool) void {
    const before = csr.clearSstatus(csr.Sstatus.sie);
    defer if (before & csr.Sstatus.sie != 0) csr.setSstatus(csr.Sstatus.sie);
    const old = select(enabled + (id / 64) * 2);
    defer _ = select(old);
    const mask = @as(usize, 1) << @as(u6, @truncate(id));
    if (on) {
        asm volatile ("csrs 0x151, %[mask]"
            :
            : [mask] "r" (mask),
            : .{ .memory = true });
    } else {
        asm volatile ("csrc 0x151, %[mask]"
            :
            : [mask] "r" (mask),
            : .{ .memory = true });
    }
}

/// Atomically consume the highest priority enabled identity via STOPEI.
pub fn claim() ?u32 {
    const value = asm volatile ("csrrw %[value], 0x15c, zero"
        : [value] "=r" (-> usize),
        :
        : .{ .memory = true });
    const id: u32 = @intCast((value >> 16) & 0x7ff);
    return if (id == 0) null else id;
}

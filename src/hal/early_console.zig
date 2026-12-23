//! Layer 0 boot diagnostics on CPUs without a firmware console.
//! The BSP is the only writer until the permanent console takes over.

var bytes: [8192]u8 = undefined;
var used: usize = 0;

/// Capture bounded output while the BSP is the sole writer.
pub fn writeByte(byte: u8) void {
    if (used < bytes.len) {
        bytes[used] = byte;
        used += 1;
    }
}

/// Hand the early boot stream to the permanent console once.
pub fn drain(put: *const fn (u8) void) void {
    for (bytes[0..used]) |byte| put(byte);
    used = 0;
}

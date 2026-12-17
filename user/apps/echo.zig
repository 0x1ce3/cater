//! Standalone `/bin/echo` U-mode utility.

const cater = @import("cater");

/// Prints all command-line arguments separated by single spaces followed by a newline.
pub fn main(args: []const [:0]const u8) u8 {
    for (args[1..], 0..) |arg, idx| {
        if (idx > 0) cater.io.writeAll(1, " ");
        cater.io.writeAll(1, arg);
    }
    cater.io.writeAll(1, "\n");
    return 0;
}

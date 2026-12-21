//! Layer 0 Linux terminal ABI for the serial console. All fields are
//! value types. The kernel exchanges the 36-byte record used by TCGETS,
//! independent of additional storage in a C library's struct termios.

const std = @import("std");

/// Read the kernel termios record.
pub const TCGETS: u32 = 0x5401;
/// Replace terminal modes immediately.
pub const TCSETS: u32 = 0x5402;
/// Replace modes after output drains.
pub const TCSETSW: u32 = 0x5403;
/// Replace modes and flush unread input.
pub const TCSETSF: u32 = 0x5404;
/// Drain output when the argument is nonzero.
pub const TCSBRK: u32 = 0x5409;
/// Flush one or both terminal queues.
pub const TCFLSH: u32 = 0x540b;
/// Acquire a controlling terminal.
pub const TIOCSCTTY: u32 = 0x540e;
/// Query the foreground process group.
pub const TIOCGPGRP: u32 = 0x540f;
/// Select the foreground process group.
pub const TIOCSPGRP: u32 = 0x5410;
/// Change the reported terminal dimensions.
pub const TIOCSWINSZ: u32 = 0x5414;
/// Count bytes ready for a read.
pub const FIONREAD: u32 = 0x541b;
/// Drop the controlling terminal.
pub const TIOCNOTTY: u32 = 0x5422;
/// Query the controlling session.
pub const TIOCGSID: u32 = 0x5429;
/// Strip the high bit of each received byte.
pub const ISTRIP: u32 = 0x20;
/// Map input LF to CR.
pub const INLCR: u32 = 0x40;
/// Discard input CR.
pub const IGNCR: u32 = 0x80;
/// Map input CR to LF.
pub const ICRNL: u32 = 0x100;
/// Erase a whole UTF-8 code point.
pub const IUTF8: u32 = 0x4000;
/// Enable output processing.
pub const OPOST: u32 = 1;
/// Expand output LF into CR LF.
pub const ONLCR: u32 = 4;
/// Deliver signal characters to the foreground job.
pub const ISIG: u32 = 1;
/// Buffer and edit complete lines.
pub const ICANON: u32 = 2;
/// Echo input characters.
pub const ECHO: u32 = 8;
/// Erase echoed input visually.
pub const ECHOE: u32 = 0x10;
/// Echo a newline after a line kill.
pub const ECHOK: u32 = 0x20;
/// Echo a completed newline with echo disabled.
pub const ECHONL: u32 = 0x40;
/// Preserve input after a signal character.
pub const NOFLSH: u32 = 0x80;
/// Stop background writers.
pub const TOSTOP: u32 = 0x100;
/// Display control characters in caret notation.
pub const ECHOCTL: u32 = 0x200;
/// Enable extended line editing.
pub const IEXTEN: u32 = 0x8000;
/// Interrupt character index.
pub const VINTR: usize = 0;
/// Quit character index.
pub const VQUIT: usize = 1;
/// Character erase index.
pub const VERASE: usize = 2;
/// Line erase index.
pub const VKILL: usize = 3;
/// End of file index.
pub const VEOF: usize = 4;
/// Read timeout in tenths of a second.
pub const VTIME: usize = 5;
/// Minimum noncanonical byte count.
pub const VMIN: usize = 6;
/// Stop character index.
pub const VSUSP: usize = 10;
/// Extra line terminator index.
pub const VEOL: usize = 11;
/// Word erase index.
pub const VWERASE: usize = 14;
/// Literal next byte index.
pub const VLNEXT: usize = 15;
/// Extended line terminator index.
pub const VEOL2: usize = 16;

/// Kernel terminal modes and control characters for the default discipline.
pub const Termios = extern struct {
    iflag: u32 = ICRNL | IUTF8,
    oflag: u32 = OPOST | ONLCR,
    cflag: u32 = 0x10b2, // B115200, CS8 and CREAD. The UART retains firmware settings.
    lflag: u32 = ISIG | ICANON | ECHO | ECHOE | ECHOK | ECHOCTL | IEXTEN,
    line: u8 = 0,
    cc: [19]u8 = .{ 3, 28, 127, 21, 4, 0, 1, 0, 17, 19, 26, 0, 18, 15, 23, 22, 0, 0, 0 },

    /// Test a control character, respecting the disabled value.
    pub fn matches(self: *const Termios, index: usize, byte: u8) bool {
        return byte != 0 and self.cc[index] == byte;
    }

    /// Report line buffering mode.
    pub fn canonical(self: *const Termios) bool {
        return self.lflag & ICANON != 0;
    }

    /// Report whether the output path should expand newlines.
    pub fn expandNewline(self: *const Termios) bool {
        return self.oflag & (OPOST | ONLCR) == OPOST | ONLCR;
    }
};

test "kernel termios offsets and serial defaults" {
    const t = std.testing;
    try t.expectEqual(36, @sizeOf(Termios));
    try t.expectEqual(17, @offsetOf(Termios, "cc"));
    var modes = Termios{};
    try t.expect(modes.canonical() and modes.expandNewline());
    try t.expect(modes.matches(VINTR, 3) and modes.matches(VSUSP, 26));
    try t.expect(!modes.matches(VEOL, 0));
    modes.oflag = ONLCR;
    try t.expect(!modes.expandNewline());
}

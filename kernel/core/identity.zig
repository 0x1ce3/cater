//! Layer 1 kernel identity. Compile-time constants keep uname, procfs and
//! native diagnostics consistent without any shared mutable state.

const std = @import("std");

/// Public system name.
pub const name = "Cater";
/// Major native kernel version.
pub const major = 0;
/// Minor native kernel version.
pub const minor = 2;
/// Patch level of the kernel release.
pub const patch = 0;
/// Release string used by Linux applications.
pub const release = std.fmt.comptimePrint("{d}.{d}.{d}", .{ major, minor, patch });
/// Kernel description visible in the booted system.
pub const description = name ++ " Kernel";

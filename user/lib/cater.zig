//! Unified Cater Userspace SDK root module (`cater`).
//!
//! Exposes shared ABI definitions (`abi`), Linux RISC-V POSIX wrappers (`posix`),
//! Cater Native Capability wrappers (`native`), and formatted console I/O (`io`)
//! with strictly zero imports from kernel source packages.

pub const abi = @import("cater_abi");
pub const posix = @import("posix.zig");
pub const native = @import("native.zig");
/// Dotted-decimal IPv4 parsing and formatting.
pub const ipv4 = @import("ipv4.zig");
pub const io = @import("io.zig");

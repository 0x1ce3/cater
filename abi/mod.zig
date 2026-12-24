//! Shared Cater Kernel <-> Userspace ABI contract (`cater_abi`).
//!
//! Exports both coexisting syscall personalities:
//!   - `posix`:  Target Linux ABI
//!   - `native`: Cater's collision-free `0xCA7E_0000+` Capability/VMO/Channel ABI
//!
//! Contains only pure constants and `extern struct` wire definitions with zero
//! dependencies on kernel internals so standalone userspace binaries can import
//! this module safely.

const std = @import("std");

/// Machine field reported by the selected kernel and Linux ELF loader.
pub const machine = @tagName(@import("guest").arch);
/// Interpreter supplied by the pinned guest root filesystem.
pub const interpreter = "/lib/ld-musl-" ++ machine ++ ".so.1";

/// Network interface indexes and Linux request layouts.
pub const net_link = @import("net_link.zig");

/// File notification records, events and watch options.
pub const inotify = @import("linux/inotify.zig");

/// Kernel log actions and Linux character-device records.
pub const kmsg = @import("linux/kmsg.zig");

/// Linux route netlink messages and attribute views.
pub const netlink = @import("linux/netlink.zig");

/// Network-order IPv6 addresses.
pub const ipv6 = @import("ipv6.zig");

/// UTC calendar conversions shared with filesystem timestamps.
pub const calendar = @import("calendar.zig");

/// Decode Linux syscall arguments for the selected target.
pub const linux_call = @import("linux/call.zig");

/// Linux POSIX ABI constants and wire structures.
pub const posix = @import("linux/mod.zig");

/// Cater Native Object/Capability ABI constants and wire structures.
pub const native = @import("native/mod.zig");

test "ABI namespaces are disjoint and wire layouts match expected sizes" {
    _ = linux_call;
    _ = posix.Futex;
    _ = posix.cmsg;
    _ = posix.usage;
    _ = posix.tty;
    _ = native.ProcessInfo;
    _ = native.monitor;
    _ = calendar;
    _ = inotify;
    _ = kmsg;
    _ = ipv6;
    _ = net_link;
    _ = netlink;
    const testing = std.testing;

    try testing.expectEqual(0xCA7E_0005, native.Sys.io_stats);
    try testing.expectEqual(0xCA7E_0006, native.Sys.system_stats);
    try testing.expectEqual(40, @sizeOf(native.IoStats));
    try testing.expectEqual(32, @offsetOf(native.IoStats, "avoided_sleeps"));
    try testing.expect(posix.Sys.wait4 < native.syscall_base);
    try testing.expectEqual(@as(u64, 0xCA7E_0000), native.Sys.sys_info);
    try testing.expectEqual(@as(i64, -14), posix.negErrno(.EFAULT));
    try testing.expectEqual(@as(usize, if (@import("guest").arch == .x86_64) 144 else 128), @sizeOf(posix.Stat));
    try testing.expectEqual(@as(usize, 48), @sizeOf(native.SysInfo));
    try testing.expectEqual(@as(usize, 16), @sizeOf(native.PciInfo));
    try testing.expectEqual(@as(usize, 24), @offsetOf(native.TcpStats, "acked"));
    try testing.expectEqual(@as(usize, 56), @offsetOf(native.TcpStats, "retransmits"));
    try testing.expectEqual(@as(usize, 40), @sizeOf(native.NetInfo));
    try testing.expectEqual(@as(usize, 48), @sizeOf(native.NetConfig));
    try testing.expectEqual(@as(usize, 40), @offsetOf(native.NetConfig, "dns"));
    try testing.expectEqual(@as(usize, 32), @sizeOf(native.ChannelSendMsg));
    try testing.expectEqual(@as(usize, 48), @sizeOf(native.ChannelRecvMsg));
}

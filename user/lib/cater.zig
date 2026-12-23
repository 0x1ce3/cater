//! Unified Cater Userspace SDK root module (`cater`).
//!
//! Exposes shared ABI definitions (`abi`), Linux POSIX wrappers (`posix`),
//! Cater Native Capability wrappers (`native`), and formatted console I/O (`io`)
//! with strictly zero imports from kernel source packages.

/// Shared kernel and userspace definitions.
pub const abi = @import("cater_abi");
/// POSIX system calls.
pub const posix = @import("posix.zig");
/// Counter and timer records and fixed-capacity epoll loops.
pub const events = @import("events.zig");
/// Buffered file and directory watches with optional timeouts.
pub const notify = @import("notify.zig");
/// Kernel log readers, local datagrams and syslog priorities.
pub const logs = @import("logs.zig");
/// Joinable freestanding user threads with guarded stacks.
pub const Thread = @import("thread.zig").Thread;
/// Unix98 pseudoterminals and controlling-session launch.
pub const pty = @import("pty.zig");
/// Native capability operations.
pub const native = @import("native.zig");
/// PCI location selectors for the boot inventory.
pub const pci = @import("pci.zig");
/// Typed IPv4 and IPv6 socket endpoints.
pub const Endpoint = @import("inet.zig").Endpoint;
/// Shared device and family options for network commands.
pub const LinkOptions = @import("inet.zig").LinkOptions;
/// DNS transport with independent query and resolver address families.
pub const resolver = @import("resolver.zig");
/// Local, connected and default routes over NETLINK_ROUTE.
pub const routes = @import("routes.zig");
/// Plain HTTP request targets and bracketed addresses.
pub const http = @import("http.zig");
/// Dotted-decimal IPv4 parsing and formatting.
pub const ipv4 = @import("ipv4.zig");
/// Numeric IPv6 addresses and link zones.
pub const ipv6 = @import("ipv6.zig");
/// Connected local sockets, credentials and descriptor passing.
pub const local = @import("local.zig");
/// Service control and startup notification for supervised programs.
pub const service = @import("service.zig");
/// UDP per-packet send settings and decoded receive metadata.
pub const udp = @import("udp.zig");
/// Scoped IPv6 UDP, packet metadata and group membership.
pub const udp6 = @import("udp6.zig");
/// Parse and format UTC timestamps without allocating.
pub const datetime = @import("datetime.zig");
/// Whole-machine counters and per-CPU samples.
pub const monitor = @import("monitor.zig");
/// Bounded reads of process records, links and descriptor metadata.
pub const procfs = @import("procfs.zig");
/// Decode grants and waiters from /proc/locks.
pub const locks = @import("locks.zig");
/// Checked directory iteration and depth-first traversal.
pub const directory = @import("directory.zig");
/// Create or replace directory entries with symbolic or hard links.
pub const links = @import("links.zig");
/// Parent and child synchronization for process group launch.
pub const JobGate = @import("job_gate.zig");
/// Command lookup and execution with the calling process environment.
pub const command = @import("command.zig");
/// Console and file I/O helpers.
pub const io = @import("io.zig");

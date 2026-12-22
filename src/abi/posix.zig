//! Linux RISC-V 64 POSIX syscall ABI constants and wire structures.
//!
//! Layer 0 shared contract imported by both the kernel (`src/personalities/posix.zig`)
//! and standalone userspace programs (`user/lib/posix.zig`) via the `cater_abi`
//! module. Follows upstream Linux `asm-generic/unistd.h` numbering for `riscv64`.

const std = @import("std");

/// Upstream Linux `riscv64` (`asm-generic/unistd.h`) syscall numbers.
pub const Sys = struct {
    pub const getcwd: u64 = 17;
    /// Create a pollable 64-bit counter or semaphore.
    pub const eventfd2: u64 = 19;
    /// Create a Linux event poll set.
    pub const epoll_create1: u64 = 20;
    /// Add, modify or delete an open file subscription.
    pub const epoll_ctl: u64 = 21;
    /// Wait for ready subscriptions with a millisecond timeout.
    pub const epoll_pwait: u64 = 22;
    pub const dup: u64 = 23;
    pub const dup3: u64 = 24;
    /// Descriptor and open file status operations.
    pub const fcntl: u64 = 25;
    /// Allocate an anonymous file notification queue.
    pub const inotify_init1: u64 = 26;
    /// Create or update one inode watch.
    pub const inotify_add_watch: u64 = 27;
    /// Remove one watch by descriptor.
    pub const inotify_rm_watch: u64 = 28;
    /// Query a device through its descriptor.
    pub const ioctl: u64 = 29;
    /// Change an advisory whole-file lock on an open description.
    pub const flock: u64 = 32;
    pub const mkdirat: u64 = 34;
    pub const unlinkat: u64 = 35;
    /// Set the length of an existing file by path.
    pub const truncate: u64 = 45;
    /// Set the length through a writable file descriptor.
    pub const ftruncate: u64 = 46;
    pub const chdir: u64 = 49;
    /// Change working directory using a retained descriptor.
    pub const fchdir: u64 = 50;
    pub const openat: u64 = 56;
    pub const close: u64 = 57;
    pub const pipe2: u64 = 59;
    pub const getdents64: u64 = 61;
    pub const lseek: u64 = 62;
    pub const read: u64 = 63;
    pub const write: u64 = 64;
    /// Scatter one read across multiple output buffers.
    pub const readv: u64 = 65;
    pub const writev: u64 = 66;
    /// Read at an explicit file position without advancing the descriptor.
    pub const pread64: u64 = 67;
    /// Write without changing the open description cursor.
    pub const pwrite64: u64 = 68;
    /// Read a vector starting at an explicit offset.
    pub const preadv: u64 = 69;
    /// Write a vector starting at an explicit offset.
    pub const pwritev: u64 = 70;
    /// Transfer a regular file directly to an output descriptor.
    pub const sendfile: u64 = 71;
    /// Wait for read, write and exception sets with an optional signal mask.
    pub const pselect6: u64 = 72;
    /// Wait for a set of descriptors with a timespec timeout.
    pub const ppoll: u64 = 73;
    /// Open or reconfigure a descriptor for queued signals.
    pub const signalfd4: u64 = 74;
    /// Transfer a userspace vector to or from a pipe.
    pub const vmsplice: u64 = 75;
    /// Move a byte range through at least one pipe.
    pub const splice: u64 = 76;
    /// Copy a pipe prefix to a second pipe without consuming input.
    pub const tee: u64 = 77;
    /// Read the target of a descriptor or working-directory link.
    pub const readlinkat: u64 = 78;
    pub const fstatat: u64 = 79;
    pub const fstat: u64 = 80;
    /// Persist file data and metadata.
    pub const fsync: u64 = 82;
    /// Persist file data and metadata needed for subsequent reads.
    pub const fdatasync: u64 = 83;
    /// Open a pollable timer on the selected clock.
    pub const timerfd_create: u64 = 85;
    /// Arm, rearm or disarm a timer descriptor.
    pub const timerfd_settime: u64 = 86;
    /// Read the interval and time remaining on a timer.
    pub const timerfd_gettime: u64 = 87;
    /// Update access and modification times by path or descriptor.
    pub const utimensat: u64 = 88;
    pub const exit: u64 = 93;
    pub const exit_group: u64 = 94;
    /// Wait for selected child transitions and optionally retain their status.
    pub const waitid: u64 = 95;
    pub const set_tid_address: u64 = 96;
    /// Wait, wake or requeue threads on a 32-bit user word.
    pub const futex: u64 = 98;
    /// Register the calling thread's robust mutex list.
    pub const set_robust_list: u64 = 99;
    /// Inspect a robust mutex list registration.
    pub const get_robust_list: u64 = 100;
    pub const nanosleep: u64 = 101;
    /// Read the process's real, virtual or profiling interval.
    pub const getitimer: u64 = 102;
    /// Replace a process interval timer.
    pub const setitimer: u64 = 103;
    /// Allocate a per-process clock timer.
    pub const timer_create: u64 = 107;
    /// Read a POSIX timer's remaining time and interval.
    pub const timer_gettime: u64 = 108;
    /// Read the last delivered notification's overrun count.
    pub const timer_getoverrun: u64 = 109;
    /// Arm or disarm a relative or absolute POSIX timer.
    pub const timer_settime: u64 = 110;
    /// Release a timer and discard any queued notification.
    pub const timer_delete: u64 = 111;
    pub const clock_gettime: u64 = 113;
    /// Query the effective resolution of a supported clock.
    pub const clock_getres: u64 = 114;
    /// Sleep until a relative or absolute clock deadline.
    pub const clock_nanosleep: u64 = 115;
    /// Retrieve kernel log records and change console filtering.
    pub const syslog: u64 = 116;
    /// Set a task's static scheduling priority.
    pub const sched_setparam: u64 = 118;
    /// Change a task's scheduling class.
    pub const sched_setscheduler: u64 = 119;
    /// Query a task's scheduling class.
    pub const sched_getscheduler: u64 = 120;
    /// Read a task's static priority.
    pub const sched_getparam: u64 = 121;
    /// Set the allowed CPUs for one live task.
    pub const sched_setaffinity: u64 = 122;
    /// Return the CPU mask of a live task.
    pub const sched_getaffinity: u64 = 123;
    /// Let another runnable thread take a turn.
    pub const sched_yield: u64 = 124;
    /// Return the highest static priority for a scheduling class.
    pub const sched_get_priority_max: u64 = 125;
    /// Return the lowest static priority for a scheduling class.
    pub const sched_get_priority_min: u64 = 126;
    /// Read a task's time slice.
    pub const sched_rr_get_interval: u64 = 127;
    /// Send a signal to a process.
    pub const kill: u64 = 129;
    /// Send a signal to a thread.
    pub const tkill: u64 = 130;
    /// Send a signal after checking both process and thread IDs.
    pub const tgkill: u64 = 131;
    /// Query or change the alternate stack.
    pub const sigaltstack: u64 = 132;
    /// Atomically replace the mask and sleep until delivery.
    pub const rt_sigsuspend: u64 = 133;
    /// Query or install a signal disposition.
    pub const rt_sigaction: u64 = 134;
    /// Query or update the calling thread's signal mask.
    pub const rt_sigprocmask: u64 = 135;
    /// Query pending blocked signals.
    pub const rt_sigpending: u64 = 136;
    /// Consume one matching signal, optionally with a deadline.
    pub const rt_sigtimedwait: u64 = 137;
    /// Send a signal carrying an application value.
    pub const rt_sigqueueinfo: u64 = 138;
    /// Resume the user context saved by the kernel for a handler.
    pub const rt_sigreturn: u64 = 139;
    /// Change nice values by TID, group or user.
    pub const setpriority: u64 = 140;
    /// Return the largest raw priority among selected threads.
    pub const getpriority: u64 = 141;
    /// Report process and reaped child times in user clock ticks.
    pub const times: u64 = 153;
    /// Assign the caller or one of its children to a process group.
    pub const setpgid: u64 = 154;
    /// Query a process group.
    pub const getpgid: u64 = 155;
    /// Query a session.
    pub const getsid: u64 = 156;
    /// Start a session with the caller as group and session leader.
    pub const setsid: u64 = 157;
    pub const uname: u64 = 160;
    /// Query a process limit pair.
    pub const getrlimit: u64 = 163;
    /// Replace a process limit pair.
    pub const setrlimit: u64 = 164;
    /// Sample current thread, process or collected child resource usage.
    pub const getrusage: u64 = 165;
    /// Exchange the process creation mask.
    pub const umask: u64 = 166;
    /// Return the running CPU and NUMA node.
    pub const getcpu: u64 = 168;
    /// Read Unix time with an optional legacy UTC timezone record.
    pub const gettimeofday: u64 = 169;
    pub const getpid: u64 = 172;
    pub const getppid: u64 = 173;
    /// Real user ID.
    pub const getuid: u64 = 174;
    /// Effective user ID.
    pub const geteuid: u64 = 175;
    /// Real group ID.
    pub const getgid: u64 = 176;
    /// Effective group ID.
    pub const getegid: u64 = 177;
    pub const gettid: u64 = 178;
    /// Read Linux uptime, load averages, memory and task totals.
    pub const sysinfo: u64 = 179;
    /// Allocate a socket descriptor.
    pub const socket: u64 = 198;
    /// Create two connected local sockets and publish both descriptors.
    pub const socketpair: u64 = 199;
    /// Bind an IPv4 socket to a local address and port.
    pub const bind: u64 = 200;
    /// Enable passive TCP opens on a socket.
    pub const listen: u64 = 201;
    /// Take the oldest completed connection from a listener.
    pub const accept: u64 = 202;
    /// Connect a socket to a remote address.
    pub const connect: u64 = 203;
    /// Query the local address of a socket.
    pub const getsockname: u64 = 204;
    /// Query the default UDP peer or a connected TCP peer.
    pub const getpeername: u64 = 205;
    /// Send bytes on a stream or one addressed datagram.
    pub const sendto: u64 = 206;
    /// Receive stream data or one datagram with an optional source.
    pub const recvfrom: u64 = 207;
    /// Set a socket option.
    pub const setsockopt: u64 = 208;
    /// Read a socket option.
    pub const getsockopt: u64 = 209;
    /// Disable one or both directions of a connected socket.
    pub const shutdown: u64 = 210;
    /// Send one message from an array of buffers.
    pub const sendmsg: u64 = 211;
    /// Receive a message and publish its result fields.
    pub const recvmsg: u64 = 212;
    pub const brk: u64 = 214;
    pub const munmap: u64 = 215;
    pub const clone: u64 = 220;
    pub const execve: u64 = 221;
    pub const mmap: u64 = 222;
    /// Replace the permissions of a mapped page range.
    pub const mprotect: u64 = 226;
    /// Write modified shared file pages to disk.
    pub const msync: u64 = 227;
    /// Query page residency without faulting the input range.
    pub const mincore: u64 = 232;
    /// Queue a signal and payload to a particular thread group member.
    pub const rt_tgsigqueueinfo: u64 = 240;
    /// Accept a connection with per-descriptor flags.
    pub const accept4: u64 = 242;
    /// Receive several messages with an optional deadline.
    pub const recvmmsg: u64 = 243;
    pub const wait4: u64 = 260;
    /// Query or exchange process limits.
    pub const prlimit64: u64 = 261;
    /// Send several messages and report each byte count.
    pub const sendmmsg: u64 = 269;
    /// Change extended scheduling parameters.
    pub const sched_setattr: u64 = 274;
    /// Query extended scheduling parameters.
    pub const sched_getattr: u64 = 275;
    /// Rename within a mount, optionally rejecting replacement.
    pub const renameat2: u64 = 276;
    /// Request bytes from the system entropy source.
    pub const getrandom: u64 = 278;
    /// Copy between regular files with independent optional offsets.
    pub const copy_file_range: u64 = 285;
    /// Positional vector read with per-call flags.
    pub const preadv2: u64 = 286;
    /// Positional vector write with per-call flags.
    pub const pwritev2: u64 = 287;
    /// Read extended file metadata and optional creation time.
    pub const statx: u64 = 291;
    /// Wait for ready subscriptions with a timespec timeout.
    pub const epoll_pwait2: u64 = 441;
};

/// Allow getrandom to return EAGAIN while the device is filling a buffer.
pub const GRND_NONBLOCK: u32 = 1;
/// Select the random device with a 512-byte request limit.
pub const GRND_RANDOM: u32 = 2;
/// Permit early reads. Cater still requires device-provided bytes.
pub const GRND_INSECURE: u32 = 4;

/// Canonical POSIX error codes (returned negated in `a0` by syscall handlers).
pub const Errno = enum(u16) {
    EPERM = 1,
    ENOENT = 2,
    ESRCH = 3,
    EINTR = 4,
    EIO = 5,
    /// A filesystem socket cannot be opened as a regular file.
    ENXIO = 6,
    /// An argument vector or an individual string exceeds the exec limit.
    E2BIG = 7,
    ENOEXEC = 8,
    EBADF = 9,
    ECHILD = 10,
    EAGAIN = 11,
    ENOMEM = 12,
    EACCES = 13,
    EFAULT = 14,
    EBUSY = 16,
    EEXIST = 17,
    EXDEV = 18,
    ENODEV = 19,
    ENOTDIR = 20,
    EISDIR = 21,
    EINVAL = 22,
    EMFILE = 24,
    /// The descriptor does not support this terminal operation.
    ENOTTY = 25,
    EFBIG = 27,
    ENOSPC = 28,
    ESPIPE = 29,
    EROFS = 30,
    EPIPE = 32,
    ERANGE = 34,
    /// A blocking record lock would create a wait cycle.
    EDEADLK = 35,
    ENAMETOOLONG = 36,
    /// No space remains for a lock or pending waiter.
    ENOLCK = 37,
    ENOSYS = 38,
    ENOTEMPTY = 39,
    /// A queued descriptor would create a reference cycle.
    ELOOP = 40,
    /// A request would wrap a 64-bit file position.
    EOVERFLOW = 75,
    ENOTSOCK = 88,
    EDESTADDRREQ = 89,
    EMSGSIZE = 90,
    /// A local socket at a pathname has a different transport type.
    EPROTOTYPE = 91,
    ENOPROTOOPT = 92,
    EPROTONOSUPPORT = 93,
    ESOCKTNOSUPPORT = 94,
    EOPNOTSUPP = 95,
    EAFNOSUPPORT = 97,
    EADDRINUSE = 98,
    EADDRNOTAVAIL = 99,
    ENETUNREACH = 101,
    ECONNRESET = 104,
    ENOBUFS = 105,
    EISCONN = 106,
    ENOTCONN = 107,
    ETOOMANYREFS = 109,
    ETIMEDOUT = 110,
    ECONNREFUSED = 111,
    EHOSTUNREACH = 113,
    EALREADY = 114,
    EINPROGRESS = 115,
};

/// Encodes an `Errno` as a negative Linux syscall return value.
pub inline fn negErrno(e: Errno) i64 {
    return -@as(i64, @backingInt(e));
}

/// Sentinel directory fd passed to `*at` syscalls to resolve paths relative to cwd.
pub const AT_FDCWD: i32 = -100;
/// Fail if the destination already exists.
pub const RENAME_NOREPLACE: u32 = 1;
/// `unlinkat` flag requesting removal of a directory.
pub const AT_REMOVEDIR: u32 = 0x200;
/// Return metadata for the descriptor itself on an empty path.
pub const AT_EMPTY_PATH: u32 = 0x1000;
/// Do not follow a final symbolic link.
pub const AT_SYMLINK_NOFOLLOW: u32 = 0x100;
/// Suppress automount traversal, which local mounts never require.
pub const AT_NO_AUTOMOUNT: u32 = 0x800;
/// Request synchronized local metadata.
pub const AT_STATX_FORCE_SYNC: u32 = 0x2000;
/// Accept locally cached metadata.
pub const AT_STATX_DONT_SYNC: u32 = 0x4000;
/// Standard Linux file type, permissions, ownership, times, size and inode.
pub const STATX_BASIC_STATS: u32 = 0x7ff;
/// Request or report a file creation time.
pub const STATX_BTIME: u32 = 0x800;
/// Reserved mask bit rejected by statx.
pub const STATX_RESERVED: u32 = 0x80000000;
/// Resolve this field against the wall clock.
pub const UTIME_NOW: i64 = (1 << 30) - 1;
/// Leave the corresponding timestamp unmodified.
pub const UTIME_OMIT: i64 = (1 << 30) - 2;

/// File open mode and creation flags (`openat`).
pub const O_ACCMODE: u32 = 0o3;
pub const O_RDONLY: u32 = 0;
pub const O_WRONLY: u32 = 1;
pub const O_RDWR: u32 = 2;
pub const O_CREAT: u32 = 0o100;
/// Combine with O_CREAT to create only if the name is unused.
pub const O_EXCL: u32 = 0o200;
/// Do not acquire a controlling terminal when opening a slave.
pub const O_NOCTTY: u32 = 0o400;
pub const O_TRUNC: u32 = 0o1000;
pub const O_APPEND: u32 = 0o2000;
/// Force append on this pwritev2 operation.
pub const RWF_APPEND: u32 = 0x10;
/// Ignore the open description's append flag for this pwritev2.
pub const RWF_NOAPPEND: u32 = 0x20;
pub const O_NONBLOCK: u32 = 0o4000;
/// Linux large-offset marker. File offsets are already 64-bit in Cater.
pub const O_LARGEFILE: u32 = 0o100000;
pub const O_DIRECTORY: u32 = 0o200000;
/// Reject a final symbolic link when opening a path.
pub const O_NOFOLLOW: u32 = 0o400000;
pub const O_CLOEXEC: u32 = 0o2000000;

/// Local interprocess socket address family.
pub const AF_UNIX: u16 = 1;
/// IPv4 socket address family.
pub const AF_INET: u16 = 2;
/// Linux kernel messaging socket family.
pub const AF_NETLINK: u16 = 16;
/// Read-only routing and interface queries.
pub const NETLINK_ROUTE: u32 = 0;
/// Remove a UDP default peer without binding a new port.
pub const AF_UNSPEC: u16 = 0;
/// Reliable byte stream socket type.
pub const SOCK_STREAM: u32 = 1;
/// Message-oriented datagram socket type.
pub const SOCK_DGRAM: u32 = 2;
/// Raw netlink messages with an explicit header.
pub const SOCK_RAW: u32 = 3;
/// Connection-oriented local sockets preserving record boundaries.
pub const SOCK_SEQPACKET: u32 = 5;
/// Set the per-descriptor close-on-exec flag at creation.
pub const SOCK_CLOEXEC: u32 = O_CLOEXEC;
/// Request nonblocking I/O on the new open description.
pub const SOCK_NONBLOCK: u32 = O_NONBLOCK;
/// Linux cmsghdr reader and bounded encoder.
pub const cmsg = @import("cmsg.zig");
/// IPv4 socket option and control level.
pub const IPPROTO_IP: u32 = 0;
/// IPv4 type of service octet.
pub const IP_TOS: u32 = 1;
/// IPv4 time to live.
pub const IP_TTL: u32 = 2;
/// Source selection on send and local destination on receive.
pub const IP_PKTINFO: u32 = 8;
/// Report the received TTL as an integer.
pub const IP_RECVTTL: u32 = 12;
/// Report the received type of service as one byte.
pub const IP_RECVTOS: u32 = 13;
/// Original datagram destination as a complete sockaddr_in.
pub const IP_ORIGDSTADDR: u32 = 20;
/// Enable IP_ORIGDSTADDR control records.
pub const IP_RECVORIGDSTADDR = IP_ORIGDSTADDR;

/// Select the IPv4 multicast egress interface.
pub const IP_MULTICAST_IF: u32 = 32;
/// Set the multicast hop limit. Zero keeps a packet on the host.
pub const IP_MULTICAST_TTL: u32 = 33;
/// Deliver a local copy to matching receivers.
pub const IP_MULTICAST_LOOP: u32 = 34;
/// Join an IPv4 group on one interface.
pub const IP_ADD_MEMBERSHIP: u32 = 35;
/// Release a membership held by this open file description.
pub const IP_DROP_MEMBERSHIP: u32 = 36;
/// Accept groups joined by other sockets on the same interface.
pub const IP_MULTICAST_ALL: u32 = 49;

/// Linux ip_mreq. Both IPv4 addresses are in network order.
pub const IpMreq = extern struct {
    imr_multiaddr: u32,
    imr_interface: u32 = 0,
};

/// Linux ip_mreqn. The interface index is in host order.
pub const IpMreqn = extern struct {
    imr_multiaddr: u32 = 0,
    imr_address: u32 = 0,
    imr_ifindex: i32 = 0,
};

/// Linux in_pktinfo. Both IPv4 fields are in network byte order.
pub const InPktInfo = extern struct {
    ipi_ifindex: i32 = 0,
    ipi_spec_dst: u32 = 0,
    ipi_addr: u32 = 0,
};

/// TCP protocol number.
pub const IPPROTO_TCP: u32 = 6;
/// UDP protocol number.
pub const IPPROTO_UDP: u32 = 17;
/// Wildcard IPv4 local address.
pub const INADDR_ANY: u32 = 0;
/// Receive without consuming the packet or byte prefix.
pub const MSG_PEEK: u32 = 0x02;
/// Control records were omitted or shortened to fit msg_control.
pub const MSG_CTRUNC: u32 = 0x08;
/// Return the complete packet size even if the buffer was shorter.
pub const MSG_TRUNC: u32 = 0x20;
/// Return immediately when the receive queue is empty.
pub const MSG_DONTWAIT: u32 = 0x40;
/// Suppress SIGPIPE on send while preserving EPIPE.
pub const MSG_NOSIGNAL: u32 = 0x4000;
/// Block for the first message only, then drain available input.
pub const MSG_WAITFORONE: u32 = 0x10000;
/// Install received descriptors with their close-on-exec flag set.
pub const MSG_CMSG_CLOEXEC: u32 = 0x40000000;
/// Stop receiving bytes.
pub const SHUT_RD: u32 = 0;
/// Send FIN after all previously written bytes.
pub const SHUT_WR: u32 = 1;
/// Stop reading and writing.
pub const SHUT_RDWR: u32 = 2;

/// Generic socket option level.
pub const SOL_SOCKET: u32 = 1;
/// Pass references to open file descriptions to a local peer.
pub const SCM_RIGHTS: u32 = 1;
/// Kernel-checked sender credentials.
pub const SCM_CREDENTIALS: u32 = 2;
/// Ask the kernel to attach sender credentials on receipt.
pub const SO_PASSCRED: u32 = 16;
/// Query the peer identity captured at connection time.
pub const SO_PEERCRED: u32 = 17;
/// Per-socket send deadline as a timeval.
pub const SO_SNDTIMEO: u32 = 21;
/// Select an interface using a Linux device name.
pub const SO_BINDTODEVICE: u32 = 25;
/// Select an interface by packet-info index.
pub const SO_BINDTOIFINDEX: u32 = 62;
/// Look up an interface name by index.
pub const SIOCGIFNAME: u32 = 0x8910;
/// Enumerate IPv4 addresses.
pub const SIOCGIFCONF: u32 = 0x8912;
/// Read interface flags.
pub const SIOCGIFFLAGS: u32 = 0x8913;
/// Read an IPv4 interface address.
pub const SIOCGIFADDR: u32 = 0x8915;
/// Read an IPv4 broadcast address.
pub const SIOCGIFBRDADDR: u32 = 0x8919;
/// Read the IPv4 network mask.
pub const SIOCGIFNETMASK: u32 = 0x891b;
/// Read the link MTU.
pub const SIOCGIFMTU: u32 = 0x8921;
/// Read the hardware type and address.
pub const SIOCGIFHWADDR: u32 = 0x8927;
/// Look up an interface index by name.
pub const SIOCGIFINDEX: u32 = 0x8933;
/// Query the software transmit queue length.
pub const SIOCGIFTXQLEN: u32 = 0x8942;
/// Read the transport protocol number.
pub const SO_PROTOCOL: u32 = 38;
/// Read the address family.
pub const SO_DOMAIN: u32 = 39;

/// Linux ucred. Cater currently runs every process with UID and GID zero.
pub const Ucred = extern struct {
    pid: i32,
    uid: u32 = 0,
    gid: u32 = 0,
};
/// Permit shared UDP binds when every participant opts in.
pub const SO_REUSEADDR: u32 = 2;
/// Authorize UDP sends to a broadcast address.
pub const SO_BROADCAST: u32 = 6;
/// Read the underlying socket type.
pub const SO_TYPE: u32 = 3;
/// Read and clear a pending asynchronous socket error.
pub const SO_ERROR: u32 = 4;
/// Reports whether a socket is listening.
pub const SO_ACCEPTCONN: u32 = 30;
/// Request a timeval with the arrival time of each datagram.
pub const SO_TIMESTAMP: u32 = 29;
/// Request a timespec with the arrival time of each datagram.
pub const SO_TIMESTAMPNS: u32 = 35;
/// Report the cumulative receive queue overflow counter on arriving datagrams.
pub const SO_RXQ_OVFL: u32 = 40;
/// Explicit time64 variant of SO_TIMESTAMP.
pub const SO_TIMESTAMP_NEW: u32 = 63;
/// Explicit time64 variant of SO_TIMESTAMPNS.
pub const SO_TIMESTAMPNS_NEW: u32 = 64;
/// Arrival time as a timeval.
pub const SCM_TIMESTAMP = SO_TIMESTAMP;
/// Arrival time as a timespec.
pub const SCM_TIMESTAMPNS = SO_TIMESTAMPNS;
/// Linux 64-bit receive timeout expressed as a timeval.
pub const SO_RCVTIMEO: u32 = 20;

/// Linux 64-bit timeval. Zero disables the receive deadline.
pub const Timeval = extern struct {
    tv_sec: i64 = 0,
    tv_usec: i64 = 0,

    /// Rejects non-normalized and overflowing intervals before conversion.
    pub fn toMicros(self: Timeval) error{InvalidArgument}!u64 {
        if (self.tv_sec < 0 or self.tv_usec < 0 or self.tv_usec >= 1_000_000) return error.InvalidArgument;
        const sec = std.math.mul(u64, @intCast(self.tv_sec), 1_000_000) catch return error.InvalidArgument;
        return std.math.add(u64, sec, @intCast(self.tv_usec)) catch return error.InvalidArgument;
    }

    /// Returns a normalized interval in seconds and microseconds.
    pub fn fromMicros(us: u64) Timeval {
        return .{ .tv_sec = @intCast(us / 1_000_000), .tv_usec = @intCast(us % 1_000_000) };
    }
};

/// Linux sockaddr_un. Abstract names may contain any byte.
pub const SockAddrUn = extern struct {
    sun_family: u16 = AF_UNIX,
    sun_path: [108]u8 = @splat(0),
};

/// A counted local address. The extra return byte permits the Linux
/// terminator for a pathname occupying the entire sun_path on input.
pub const LocalAddress = struct {
    storage: [@sizeOf(SockAddrUn) + 1]u8 = std.mem.toBytes(AF_UNIX) ++ @as([109]u8, @splat(0)),
    len: u32 = 2,

    /// Preserve all bytes of an abstract name, including trailing zeroes.
    pub fn abstract(name: []const u8) !LocalAddress {
        if (name.len > 107) return error.NameTooLong;
        var result = LocalAddress{ .len = @intCast(name.len + 3) };
        @memcpy(result.storage[3..result.len], name);
        return result;
    }

    /// Build a pathname address. Only the optional final NUL may be omitted.
    pub fn pathname(path: []const u8) !LocalAddress {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
        if (path.len > 108) return error.NameTooLong;
        var result = LocalAddress{ .len = @intCast(path.len + 3) };
        @memcpy(result.storage[2..][0..path.len], path);
        return result;
    }

    /// Decode a family-only, abstract or filesystem name without reading padding.
    pub fn decode(wire: []const u8) !LocalAddress {
        if (wire.len < 2 or wire.len > @sizeOf(SockAddrUn)) return error.InvalidArgument;
        if (std.mem.bytesToValue(u16, wire[0..2]) != AF_UNIX) return error.AddressFamilyUnsupported;
        if (wire.len == 2) return .{};
        if (wire[2] == 0) return abstract(wire[3..]);
        return pathname(std.mem.sliceTo(wire[2..], 0));
    }

    /// Slice for bind, connect and addressed datagram sends.
    pub fn input(self: *const LocalAddress) []const u8 {
        return self.storage[0..@min(self.len, @sizeOf(SockAddrUn))];
    }

    /// Return the exact address, including any appended pathname terminator.
    pub fn bytes(self: *const LocalAddress) []const u8 {
        return self.storage[0..self.len];
    }

    /// Return a filesystem path excluding NUL, or null for any other address.
    pub fn pathName(self: *const LocalAddress) ?[]const u8 {
        if (self.len <= 2 or self.storage[2] == 0) return null;
        return self.storage[2 .. self.len - 1];
    }
};

test "local addresses preserve embedded zeroes and distinguish unnamed sockets" {
    const t = std.testing;
    const unnamed = try LocalAddress.decode(std.mem.asBytes(&AF_UNIX));
    const empty = try LocalAddress.abstract("");
    try t.expectEqual(2, unnamed.len);
    try t.expectEqual(3, empty.len);
    const name = try LocalAddress.abstract("a\x00b\x00");
    const copy = try LocalAddress.decode(name.input());
    try t.expectEqualSlices(u8, "a\x00b\x00", copy.bytes()[3..]);
    try t.expect(copy.pathName() == null);
    try t.expectError(error.NameTooLong, LocalAddress.abstract(&@as([108]u8, @splat('x'))));
    try t.expectError(error.AddressFamilyUnsupported, LocalAddress.decode(std.mem.asBytes(&AF_INET)));
    try t.expectError(error.InvalidArgument, LocalAddress.decode(&.{0}));
}

test "local pathname lengths include one terminator even at the 108-byte boundary" {
    const t = std.testing;
    var padded = SockAddrUn{};
    @memcpy(padded.sun_path[0..5], "abc\x00d");
    const name = try LocalAddress.decode(std.mem.asBytes(&padded));
    try t.expectEqual(6, name.len);
    try t.expectEqualSlices(u8, "abc", name.pathName().?);
    const full = try LocalAddress.pathname(&@as([108]u8, @splat('z')));
    try t.expectEqual(110, full.input().len);
    const returned = try LocalAddress.decode(full.input());
    try t.expectEqual(111, returned.len);
    try t.expectEqual(0, returned.bytes()[110]);
    try t.expectEqualSlices(u8, &@as([108]u8, @splat('z')), returned.pathName().?);
    try t.expectError(error.NameTooLong, LocalAddress.pathname(&@as([109]u8, @splat('z'))));
    try t.expectError(error.InvalidArgument, LocalAddress.pathname("a\x00b"));
}

/// Linux sockaddr_in. The family is native endian, the port and address
/// are stored in wire order independently of host endianness.
pub const SockAddrIn = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [8]u8 = @splat(0),

    /// Encodes a numeric IPv4 address and port, both in host byte order.
    pub fn init(address: u32, port: u16) SockAddrIn {
        return .{
            .sin_port = std.mem.nativeToBig(u16, port),
            .sin_addr = std.mem.nativeToBig(u32, address),
        };
    }

    /// Returns the IPv4 address with its first octet in bits 31 through 24.
    pub fn addressValue(self: SockAddrIn) u32 {
        return std.mem.bigToNative(u32, self.sin_addr);
    }

    /// Returns the destination port in host byte order.
    pub fn portValue(self: SockAddrIn) u16 {
        return std.mem.bigToNative(u16, self.sin_port);
    }
};

/// File seek origin constants (`lseek`).
pub const SEEK_SET: u32 = 0;
pub const SEEK_CUR: u32 = 1;
pub const SEEK_END: u32 = 2;
/// Seek a kernel message stream to the last clear position.
pub const SEEK_DATA: u32 = 3;

/// Memory protection flags (`mmap`).
pub const PROT_NONE: u32 = 0x0;
pub const PROT_READ: u32 = 0x1;
pub const PROT_WRITE: u32 = 0x2;
pub const PROT_EXEC: u32 = 0x4;

/// Memory mapping flags (`mmap`).
pub const MAP_SHARED: u32 = 0x01;
pub const MAP_PRIVATE: u32 = 0x02;
pub const MAP_FIXED: u32 = 0x10;
pub const MAP_ANONYMOUS: u32 = 0x20;
/// Wait for file writeback and the device cache barrier.
pub const MS_SYNC: u32 = 4;

/// `wait4` non-blocking flag.
pub const WNOHANG: u32 = 1;

/// Linux futex commands and modifiers supported by the kernel.
pub const Futex = struct {
    /// Compare and wait with an optional relative timeout.
    pub const wait: u32 = 0;
    /// Notify a bounded number of waiters.
    pub const wake: u32 = 1;
    /// Wake a prefix of a queue and transfer more waiters.
    pub const requeue: u32 = 3;
    /// Require a matching source value before requeueing.
    pub const cmp_requeue: u32 = 4;
    /// Subscribe to selected wake bits with an absolute deadline.
    pub const wait_bitset: u32 = 9;
    /// Notify only waiters with intersecting bits.
    pub const wake_bitset: u32 = 10;
    /// Use a process-local key even on a shared mapping.
    pub const private: u32 = 128;
    /// Select the realtime clock for an absolute wait.
    pub const clock_realtime: u32 = 256;
    /// A wake mask matching all waiters.
    pub const any: u32 = 0xffff_ffff;
};

/// Linux robust_list_head on a 64-bit user ABI.
pub const RobustListHead = extern struct {
    next: u64,
    futex_offset: i64,
    pending: u64,
};

/// Linux clone flags for a single thread group with shared resources.
pub const Clone = struct {
    /// Linux vfork and posix_spawn request CLONE_VM | CLONE_VFORK | SIGCHLD.
    pub const vfork: u64 = 0x100 | 0x4000 | SIGCHLD;
    /// Address space, filesystem view, descriptors, dispositions and thread group.
    pub const thread: u64 = 0x100 | 0x200 | 0x400 | 0x800 | 0x1_0000;
    /// Share System V semaphore adjustments. No semaphore operations exist yet.
    pub const sysvsem: u64 = 0x4_0000;
    /// Supply the initial user TLS pointer.
    pub const settls: u64 = 0x8_0000;
    /// Publish the new TID to the parent before returning.
    pub const parent_settid: u64 = 0x10_0000;
    /// Clear a child word and wake a waiter when the thread exits.
    pub const child_cleartid: u64 = 0x20_0000;
    /// Historical no-op still supplied by musl.
    pub const detached: u64 = 0x40_0000;
    /// Publish the TID to the child before its first user instruction.
    pub const child_settid: u64 = 0x100_0000;

    /// Reject unimplemented resource-sharing combinations and exit signals.
    pub fn isThread(flags: u64) bool {
        const allowed = thread | sysvsem | settls | parent_settid | child_cleartid | detached | child_settid;
        return flags & thread == thread and flags & ~allowed == 0;
    }
};
/// Report a child stopped by a signal.
pub const WUNTRACED: u32 = 2;
/// Select stopped child transitions with waitid.
pub const WSTOPPED: u32 = WUNTRACED;
/// Select exited or killed children with waitid.
pub const WEXITED: u32 = 4;
/// Inspect a transition without consuming it.
pub const WNOWAIT: u32 = 0x0100_0000;
/// Wait for any child.
pub const P_ALL: u32 = 0;
/// Wait for a specified child.
pub const P_PID: u32 = 1;
/// Wait for children in a process group.
pub const P_PGID: u32 = 2;
/// Child returned an exit status.
pub const CLD_EXITED: i32 = 1;
/// Child terminated due to a signal.
pub const CLD_KILLED: i32 = 2;
/// Child stopped due to a signal.
pub const CLD_STOPPED: i32 = 5;
/// Child resumed after a stop.
pub const CLD_CONTINUED: i32 = 6;
/// Report a child resumed by SIGCONT.
pub const WCONTINUED: u32 = 8;

/// Directory entry type codes (`getdents64`).
pub const DT_UNKNOWN: u8 = 0;
pub const DT_FIFO: u8 = 1;
/// Linux directory entry type for a socket.
pub const DT_SOCK: u8 = 12;
pub const DT_CHR: u8 = 2;
pub const DT_DIR: u8 = 4;
pub const DT_REG: u8 = 8;
/// Directory entry for a symbolic link.
pub const DT_LNK: u8 = 10;

/// File type mode bits (`Stat.st_mode`).
pub const S_IFMT: u32 = 0o170000;
/// Socket inode type for fstat.
pub const S_IFSOCK: u32 = 0o140000;
pub const S_IFIFO: u32 = 0o010000;
pub const S_IFCHR: u32 = 0o020000;
pub const S_IFDIR: u32 = 0o040000;
pub const S_IFREG: u32 = 0o100000;
/// Mode bits for a symbolic link.
pub const S_IFLNK: u32 = 0o120000;

/// Hangup on controlling terminal.
pub const SIGHUP = 1;
/// Terminal interrupt.
pub const SIGINT = 2;
/// Terminal quit.
pub const SIGQUIT = 3;
/// Illegal instruction.
pub const SIGILL: i32 = 4;
/// Breakpoint trap.
pub const SIGTRAP: i32 = 5;
/// Invalid memory backing.
pub const SIGBUS: i32 = 7;
/// Uncatchable termination.
pub const SIGKILL = 9;
/// First application-defined signal.
pub const SIGUSR1 = 10;
/// Invalid memory access.
pub const SIGSEGV: i32 = 11;
/// Second application-defined signal.
pub const SIGUSR2 = 12;
/// Write to a closed stream.
pub const SIGPIPE: i32 = 13;
/// Elapsed interval timer expiration.
pub const SIGALRM = 14;
/// Termination request.
pub const SIGTERM = 15;
/// Child status change and the clone exit signal for a new process.
pub const SIGCHLD: u32 = 17;
/// Resume a stopped process.
pub const SIGCONT = 18;
/// Uncatchable stop.
pub const SIGSTOP = 19;
/// Stop on terminal request.
pub const SIGTSTP = 20;
/// Background terminal input.
pub const SIGTTIN = 21;
/// Background terminal output.
pub const SIGTTOU = 22;
/// Urgent socket data.
pub const SIGURG = 23;
/// Process CPU time crossed a soft limit.
pub const SIGXCPU = 24;
/// A file operation exceeded the process size limit.
pub const SIGXFSZ = 25;
/// User CPU interval timer expiration.
pub const SIGVTALRM = 26;
/// Combined CPU interval timer expiration.
pub const SIGPROF = 27;
/// Terminal resize.
pub const SIGWINCH = 28;
/// First queued kernel signal. Libc may reserve a subset.
pub const SIGRTMIN = 32;
/// Last signal representable in the kernel mask.
pub const SIGRTMAX = 64;

/// Use the default disposition.
pub const SIG_DFL = 0;
/// Discard this signal.
pub const SIG_IGN = 1;
/// Suppress stop and continue notifications.
pub const SA_NOCLDSTOP = 1;
/// Release exited children without wait4.
pub const SA_NOCLDWAIT = 2;
/// Supply siginfo and context arguments to the handler.
pub const SA_SIGINFO = 4;
/// Prefer the alternate signal stack.
pub const SA_ONSTACK = 0x0800_0000;
/// Restart eligible interrupted calls.
pub const SA_RESTART = 0x1000_0000;
/// Permit a handler to receive the same signal recursively.
pub const SA_NODEFER = 0x4000_0000;
/// Restore the default disposition on entry.
pub const SA_RESETHAND = 0x8000_0000;
/// Linux kernel action layout on targets without SA_RESTORER.
pub const SigAction = extern struct {
    handler: u64 = SIG_DFL,
    flags: u64 = 0,
    mask: u64 = 0,
};

/// The current stack pointer lies on the alternate stack.
pub const SS_ONSTACK = 1;
/// No alternate stack is installed.
pub const SS_DISABLE = 2;
/// Linux stack_t with explicit padding for safe copyout.
pub const SigStack = extern struct {
    sp: u64 = 0,
    flags: i32 = SS_DISABLE,
    _pad: u32 = 0,
    size: u64 = 0,

    /// Test an active downward-growing stack without wrapping the endpoint.
    pub fn contains(self: SigStack, sp: u64) bool {
        return self.size != 0 and sp > self.sp and sp - self.sp <= self.size;
    }
};

/// Linux siginfo_t. The union starts at byte 16 on 64-bit targets.
pub const SigInfo = extern struct {
    signo: i32,
    err: i32 = 0,
    code: i32 = 0,
    _pad: u32 = 0,
    sender: u64 = 0,
    value: u64 = 0,
    utime: i64 = 0,
    stime: i64 = 0,
    _reserved: [80]u8 = @splat(0),

    /// Linux timer ID in the SI_TIMER union on little-endian targets.
    pub fn timerId(self: SigInfo) u32 {
        return @truncate(self.sender);
    }

    /// Additional expirations in this timer notification.
    pub fn timerOverrun(self: SigInfo) u32 {
        return @truncate(self.sender >> 32);
    }
};

/// Linux signalfd_siginfo. Use explicit padding so every output byte is
/// initialized, even for sources that carry only a signal number and PID.
pub const SignalFdInfo = extern struct {
    signo: u32,
    err: i32 = 0,
    code: i32 = 0,
    pid: u32 = 0,
    uid: u32 = 0,
    fd: i32 = 0,
    tid: u32 = 0,
    band: u32 = 0,
    overrun: u32 = 0,
    trapno: u32 = 0,
    status: i32 = 0,
    int: i32 = 0,
    ptr: u64 = 0,
    utime: u64 = 0,
    stime: u64 = 0,
    addr: u64 = 0,
    addr_lsb: u16 = 0,
    _pad: u16 = 0,
    syscall: i32 = 0,
    call_addr: u64 = 0,
    arch: u32 = 0,
    _reserved: [28]u8 = @splat(0),
};

test "signal descriptors preserve Linux RISC-V 64 record alignment" {
    const t = std.testing;
    try t.expectEqual(74, Sys.signalfd4);
    try t.expectEqual(240, Sys.rt_tgsigqueueinfo);
    try t.expectEqual(128, @sizeOf(SigInfo));
    try t.expectEqual(32, @offsetOf(SigInfo, "utime"));
    try t.expectEqual(40, @offsetOf(SigInfo, "stime"));
    try t.expectEqual(128, @sizeOf(SignalFdInfo));
    try t.expectEqual(12, @offsetOf(SignalFdInfo, "pid"));
    try t.expectEqual(40, @offsetOf(SignalFdInfo, "status"));
    try t.expectEqual(44, @offsetOf(SignalFdInfo, "int"));
    try t.expectEqual(48, @offsetOf(SignalFdInfo, "ptr"));
    try t.expectEqual(88, @offsetOf(SignalFdInfo, "call_addr"));
    try t.expectEqual(100, @offsetOf(SignalFdInfo, "_reserved"));
}

/// Bit for a validated Linux signal number (1..64).
pub fn signalBit(sig: u32) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

/// Signals immune to changes in disposition or the blocked set.
pub const unmaskable = signalBit(SIGKILL) | signalBit(SIGSTOP);

/// Read a hardware UTC calendar record (Linux _IOR('p', 0x09)).
pub const RTC_RD_TIME: u32 = 0x80247009;

/// Linux hardware clock layout. Years count from 1900, months from zero.
pub const RtcTime = extern struct {
    tm_sec: i32,
    tm_min: i32,
    tm_hour: i32,
    tm_mday: i32,
    tm_mon: i32,
    tm_year: i32,
    tm_wday: i32,
    tm_yday: i32,
    tm_isdst: i32 = 0,

    /// Convert an unsigned nanosecond RTC sample. Its range fits the calendar.
    pub fn fromNs(ns: u64) RtcTime {
        const d = @import("calendar.zig").Date.fromUnix(@intCast(ns / std.time.ns_per_s)).?;
        return .{
            .tm_sec = d.second,
            .tm_min = d.minute,
            .tm_hour = d.hour,
            .tm_mday = d.day,
            .tm_mon = d.month - 1,
            .tm_year = @as(i32, d.year) - 1900,
            .tm_wday = d.weekday().?,
            .tm_yday = d.ordinal().?,
        };
    }
};

test "RTC read request matches the Linux calendar and one-based ordinal" {
    const t = std.testing;
    try t.expectEqual(@sizeOf(RtcTime), (RTC_RD_TIME >> 16) & 0x3fff);
    const value = RtcTime.fromNs(951_782_400_999_999_999);
    try t.expectEqual(100, value.tm_year);
    try t.expectEqual(1, value.tm_mon);
    try t.expectEqual(29, value.tm_mday);
    try t.expectEqual(2, value.tm_wday);
    try t.expectEqual(60, value.tm_yday);
    try t.expectEqual(0, value.tm_sec);
}

/// Additional terminal requests, modes and control character indexes.
pub const tty = @import("terminal.zig");
/// Linux terminal size query.
pub const TIOCGWINSZ: u32 = 0x5413;

/// Linux terminal dimensions, in characters and optional pixels.
pub const Winsize = extern struct {
    rows: u16,
    cols: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

/// Add the selected signals to the blocked set.
pub const SIG_BLOCK: u32 = 0;
/// Remove the selected signals from the blocked set.
pub const SIG_UNBLOCK: u32 = 1;
/// Replace the blocked set.
pub const SIG_SETMASK: u32 = 2;

/// Compute a Linux signal mask, keeping SIGKILL and SIGSTOP unblocked.
pub fn updateSignalMask(old: u64, how: u32, set: u64) error{InvalidArgument}!u64 {
    const requested = switch (how) {
        SIG_BLOCK => old | set,
        SIG_UNBLOCK => old & ~set,
        SIG_SETMASK => set,
        else => return error.InvalidArgument,
    };
    return requested & ~unmaskable;
}

test "Linux terminal layout and signal masks include the highest signal" {
    const t = std.testing;
    try t.expectEqual(8, @sizeOf(Winsize));
    try t.expectEqual(24, @sizeOf(SigAction));
    try t.expectEqual(24, @sizeOf(SigStack));
    try t.expectEqual(128, @sizeOf(SigInfo));
    try t.expectEqual(16, @offsetOf(SigInfo, "sender"));
    try t.expectEqual(24, @offsetOf(SigInfo, "value"));
    try t.expectEqual(2, @offsetOf(Winsize, "cols"));
    const high = @as(u64, 1) << 63;
    try t.expectEqual(high | 1, try updateSignalMask(1, SIG_BLOCK, high | 0x40100));
    try t.expectEqual(high, try updateSignalMask(high | 1, SIG_UNBLOCK, 1));
    try t.expectEqual(0, try updateSignalMask(high, SIG_SETMASK, 0x40100));
    try t.expectError(error.InvalidArgument, updateSignalMask(0, 3, 0));
}

/// Linux thread scheduler policies and reset flag.
pub const SCHED_OTHER: u32 = 0;
/// First-in first-out real-time class.
pub const SCHED_FIFO: u32 = 1;
/// Round-robin real-time class.
pub const SCHED_RR: u32 = 2;
/// Noninteractive work without immediate wakeup preemption.
pub const SCHED_BATCH: u32 = 3;
/// Background execution with minimal CPU weight.
pub const SCHED_IDLE: u32 = 5;
/// Deadline admission policy.
pub const SCHED_DEADLINE: u32 = 6;
/// Legacy bit in the policy word for reset on fork.
pub const SCHED_RESET_ON_FORK: u32 = 0x40000000;
/// Reset privileged scheduling parameters when creating a task.
pub const SCHED_FLAG_RESET_ON_FORK: u64 = 1;
/// Preserve the class when changing parameters.
pub const SCHED_FLAG_KEEP_POLICY: u64 = 8;
/// Preserve the parameters when changing flags or class.
pub const SCHED_FLAG_KEEP_PARAMS: u64 = 16;
/// Linux priority selector for a thread ID.
pub const PRIO_PROCESS: u32 = 0;
/// Linux priority selector for a process group.
pub const PRIO_PGRP: u32 = 1;
/// Linux priority selector for a real UID.
pub const PRIO_USER: u32 = 2;

/// Static priority record exchanged by the original scheduler syscalls.
pub const SchedParam = extern struct {
    sched_priority: i32 = 0,
};

/// Version zero omits the utilization fields.
pub const sched_attr_min: u32 = 48;

/// Linux extended scheduler parameters. Fields added after version zero
/// may be absent when reading the original 48-byte record.
pub const SchedAttr = extern struct {
    size: u32 = @sizeOf(SchedAttr),
    sched_policy: u32 = SCHED_OTHER,
    sched_flags: u64 = 0,
    sched_nice: i32 = 0,
    sched_priority: u32 = 0,
    sched_runtime: u64 = 0,
    sched_deadline: u64 = 0,
    sched_period: u64 = 0,
    sched_util_min: u32 = 0,
    sched_util_max: u32 = 0,
};

test "Linux scheduler wire versions share the same prefix" {
    try std.testing.expectEqual(4, @sizeOf(SchedParam));
    try std.testing.expectEqual(56, @sizeOf(SchedAttr));
    try std.testing.expectEqual(16, @offsetOf(SchedAttr, "sched_nice"));
    try std.testing.expectEqual(24, @offsetOf(SchedAttr, "sched_runtime"));
    try std.testing.expectEqual(sched_attr_min, @offsetOf(SchedAttr, "sched_util_min"));
}

/// CPU time in seconds across all process threads.
pub const RLIMIT_CPU: u32 = 0;
/// Maximum file size in bytes.
pub const RLIMIT_FSIZE: u32 = 1;
/// Process data segment size.
pub const RLIMIT_DATA: u32 = 2;
/// Main user stack size.
pub const RLIMIT_STACK: u32 = 3;
/// Core dump size.
pub const RLIMIT_CORE: u32 = 4;
/// Resident memory limit.
pub const RLIMIT_RSS: u32 = 5;
/// Tasks charged to the caller's real user.
pub const RLIMIT_NPROC: u32 = 6;
/// Exclusive upper bound on newly allocated descriptors.
pub const RLIMIT_NOFILE: u32 = 7;
/// Locked memory size.
pub const RLIMIT_MEMLOCK: u32 = 8;
/// Virtual address space size.
pub const RLIMIT_AS: u32 = 9;
/// Filesystem locks.
pub const RLIMIT_LOCKS: u32 = 10;
/// Queued signals charged to one user.
pub const RLIMIT_SIGPENDING: u32 = 11;
/// POSIX message queue storage.
pub const RLIMIT_MSGQUEUE: u32 = 12;
/// Priority adjustment ceiling.
pub const RLIMIT_NICE: u32 = 13;
/// Real-time scheduling priority ceiling.
pub const RLIMIT_RTPRIO: u32 = 14;
/// CPU time in real-time scheduling classes.
pub const RLIMIT_RTTIME: u32 = 15;
/// Number of defined Linux resource indices.
pub const RLIM_NLIMITS: u32 = 16;
/// Linux's unsigned representation of an unbounded resource.
pub const RLIM_INFINITY: u64 = std.math.maxInt(u64);

/// Linux 64-bit soft and hard resource limits.
pub const Rlimit = extern struct {
    rlim_cur: u64 = RLIM_INFINITY,
    rlim_max: u64 = RLIM_INFINITY,
};

test "Linux resource limits use two full-width unsigned quantities" {
    try std.testing.expectEqual(16, @sizeOf(Rlimit));
    try std.testing.expectEqual(8, @offsetOf(Rlimit, "rlim_max"));
    try std.testing.expectEqual(0xffff_ffff_ffff_ffff, (Rlimit{}).rlim_cur);
}

/// CPU clock representation and resource ABI utilities.
pub const usage = @import("usage.zig");
/// Linux process times record.
pub const Tms = usage.Tms;
/// Linux 64-bit resource usage record.
pub const Rusage = usage.Rusage;
/// Collect usage for all threads in the calling process.
pub const RUSAGE_SELF: i32 = 0;
/// Collect usage for the calling Linux thread.
pub const RUSAGE_THREAD: i32 = 1;
/// Collect usage for children reaped by the calling process.
pub const RUSAGE_CHILDREN: i32 = -1;

/// Clock IDs for `clock_gettime`.
pub const CLOCK_REALTIME: u32 = 0;
pub const CLOCK_MONOTONIC: u32 = 1;
/// CPU time used by all process members.
pub const CLOCK_PROCESS_CPUTIME_ID: u32 = 2;
/// CPU time used by the calling thread.
pub const CLOCK_THREAD_CPUTIME_ID: u32 = 3;
/// Elapsed boot time. Cater currently has no suspended interval.
pub const CLOCK_BOOTTIME: u32 = 7;
/// Consume one count per eventfd read.
pub const EFD_SEMAPHORE: u32 = 1;
/// Interpret the initial expiration as a clock reading.
pub const TFD_TIMER_ABSTIME: u32 = 1;
/// Request notification of discontinuous clock steps.
pub const TFD_TIMER_CANCEL_ON_SET: u32 = 2;

/// Add a file to the interest list.
pub const EPOLL_CTL_ADD: u32 = 1;
/// Delete an interest without reading a replacement event.
pub const EPOLL_CTL_DEL: u32 = 2;
/// Change an interest and reactivate one-shot delivery.
pub const EPOLL_CTL_MOD: u32 = 3;
/// Disable a subscription following a successful delivery.
pub const EPOLLONESHOT: u32 = 1 << 30;
/// Request edge-triggered delivery.
pub const EPOLLET: u32 = 1 << 31;

/// Linux RISC-V 64 epoll_event uses a naturally aligned data union.
/// The padding is always initialized before copying an event to userspace.
pub const EpollEvent = extern struct {
    events: u32,
    padding: u32 = 0,
    data: u64 = 0,
};

/// An interval measured on the elapsed clock.
pub const ITIMER_REAL: u32 = 0;
/// An interval measured on process user time.
pub const ITIMER_VIRTUAL: u32 = 1;
/// An interval measured on process user and kernel time.
pub const ITIMER_PROF: u32 = 2;
/// Expire at the absolute clock value.
pub const TIMER_ABSTIME: u32 = 1;
/// Deliver a process signal.
pub const SIGEV_SIGNAL: i32 = 0;
/// Do not notify on expiry.
pub const SIGEV_NONE: i32 = 1;
/// Deliver a signal to a specified member of the thread group.
pub const SIGEV_THREAD_ID: i32 = 4;
/// A POSIX timer supplied the signal.
pub const SI_TIMER: i32 = -2;

/// Linux 64-bit sigevent. Only the kernel's signal and TID fields are used.
pub const SigEvent = extern struct {
    value: u64 = 0,
    signo: i32 = SIGALRM,
    notify: i32 = SIGEV_SIGNAL,
    tid: i32 = 0,
    _reserved: [44]u8 = @splat(0),
};

/// Linux itimerval with microsecond fractions.
pub const ItimerVal = extern struct {
    interval: Timeval = .{},
    value: Timeval = .{},
};

/// A relative interval and an initial expiration time for timerfd or timer_settime.
pub const ItimerSpec = extern struct {
    interval: Timespec = .{},
    value: Timespec = .{},
};

test "Linux signal and interval timer syscall layouts" {
    const t = std.testing;
    try t.expectEqual(64, @sizeOf(SigEvent));
    try t.expectEqual(8, @offsetOf(SigEvent, "signo"));
    try t.expectEqual(12, @offsetOf(SigEvent, "notify"));
    try t.expectEqual(16, @offsetOf(SigEvent, "tid"));
    try t.expectEqual(32, @sizeOf(ItimerVal));
    try t.expectEqual(16, @offsetOf(ItimerVal, "value"));
    try t.expectEqual(102, Sys.getitimer);
    try t.expectEqual(103, Sys.setitimer);
    try t.expectEqual(107, Sys.timer_create);
    try t.expectEqual(111, Sys.timer_delete);
}

test "Linux event descriptors use the RISC-V 64 record and syscall layout" {
    const t = std.testing;
    try t.expectEqual(16, @sizeOf(EpollEvent));
    try t.expectEqual(8, @offsetOf(EpollEvent, "data"));
    try t.expectEqual(32, @sizeOf(ItimerSpec));
    try t.expectEqual(16, @offsetOf(ItimerSpec, "value"));
    try t.expectEqual(19, Sys.eventfd2);
    try t.expectEqual(20, Sys.epoll_create1);
    try t.expectEqual(21, Sys.epoll_ctl);
    try t.expectEqual(22, Sys.epoll_pwait);
    try t.expectEqual(85, Sys.timerfd_create);
    try t.expectEqual(86, Sys.timerfd_settime);
    try t.expectEqual(87, Sys.timerfd_gettime);
    try t.expectEqual(441, Sys.epoll_pwait2);
}

/// Duplicate a descriptor at or above a given number.
pub const F_DUPFD: u32 = 0;
/// Read per-descriptor flags.
pub const F_GETFD: u32 = 1;
/// Set per-descriptor flags.
pub const F_SETFD: u32 = 2;
/// Read open file status flags.
pub const F_GETFL: u32 = 3;
/// Update mutable open file status flags.
pub const F_SETFL: u32 = 4;
/// Query a conflicting process or description lock.
pub const F_GETLK: u32 = 5;
/// Change a process record lock without waiting.
pub const F_SETLK: u32 = 6;
/// Wait for a process record lock.
pub const F_SETLKW: u32 = 7;
/// Query conflicts as an open file description.
pub const F_OFD_GETLK: u32 = 36;
/// Change an open-description lock without waiting.
pub const F_OFD_SETLK: u32 = 37;
/// Wait for an open-description lock.
pub const F_OFD_SETLKW: u32 = 38;
/// Shared record lock.
pub const F_RDLCK: i16 = 0;
/// Exclusive record lock.
pub const F_WRLCK: i16 = 1;
/// Remove a record lock or report no conflict.
pub const F_UNLCK: i16 = 2;
/// Shared BSD lock.
pub const LOCK_SH: u32 = 1;
/// Exclusive BSD lock.
pub const LOCK_EX: u32 = 2;
/// Return EAGAIN on contention.
pub const LOCK_NB: u32 = 4;
/// Drop a BSD lock on the entire file.
pub const LOCK_UN: u32 = 8;

/// Linux 64-bit fcntl record. Preserve explicit padding across usercopy.
pub const Flock = extern struct {
    l_type: i16,
    l_whence: i16 = SEEK_SET,
    pad0: u32 = 0,
    l_start: i64 = 0,
    l_len: i64 = 0,
    l_pid: i32 = 0,
    pad1: u32 = 0,
};

test "Linux file lock commands and record layout" {
    const t = std.testing;
    try t.expectEqual(32, Sys.flock);
    try t.expectEqual(32, @sizeOf(Flock));
    try t.expectEqual(8, @alignOf(Flock));
    try t.expectEqual(8, @offsetOf(Flock, "l_start"));
    try t.expectEqual(16, @offsetOf(Flock, "l_len"));
    try t.expectEqual(24, @offsetOf(Flock, "l_pid"));
    try t.expectEqual(7, F_SETLKW);
    try t.expectEqual(38, F_OFD_SETLKW);
    try t.expectEqual(15, LOCK_SH | LOCK_EX | LOCK_NB | LOCK_UN);
}

/// Duplicate a descriptor and set close-on-exec.
pub const F_DUPFD_CLOEXEC: u32 = 1030;
/// Resize the shared pipe buffer and return the resulting capacity.
pub const F_SETPIPE_SZ: u32 = 1031;
/// Return the current capacity of either pipe endpoint.
pub const F_GETPIPE_SZ: u32 = 1032;
/// Writes up to this size are atomic with respect to other pipe writers.
pub const PIPE_BUF: usize = 4096;
/// Permit page moves when available.
pub const SPLICE_F_MOVE: u32 = 1;
/// Never wait for pipe space or data on this operation.
pub const SPLICE_F_NONBLOCK: u32 = 2;
/// More data may follow this transfer.
pub const SPLICE_F_MORE: u32 = 4;
/// A vector submitted to the kernel may be treated as a gift.
pub const SPLICE_F_GIFT: u32 = 8;
/// Close this descriptor at the next successful exec.
pub const FD_CLOEXEC: u32 = 1;

/// Data, EOF or an accepted connection is available.
pub const POLLIN: u16 = 0x001;
/// Priority data available for the exception set.
pub const POLLPRI: u16 = 0x002;
/// A write can make progress.
pub const POLLOUT: u16 = 0x004;
/// An asynchronous error is pending.
pub const POLLERR: u16 = 0x008;
/// The connection or pipe has closed.
pub const POLLHUP: u16 = 0x010;
/// A nonnegative descriptor was invalid.
pub const POLLNVAL: u16 = 0x020;
/// The stream's read direction has reached shutdown.
pub const POLLRDHUP: u16 = 0x2000;

/// RISC-V 64 Linux fd_set. The syscall transfers only complete words
/// covering the requested descriptor range. Callers own all three sets.
pub const FdSet = extern struct {
    /// Number of descriptor bits in the libc ABI.
    pub const capacity = 1024;
    words: [capacity / 64]u64 = @splat(0),

    /// Request one nonnegative descriptor below capacity.
    pub fn insert(self: *FdSet, fd: usize) void {
        self.words[fd / 64] |= @as(u64, 1) << @truncate(fd);
    }

    /// Remove one descriptor.
    pub fn remove(self: *FdSet, fd: usize) void {
        self.words[fd / 64] &= ~(@as(u64, 1) << @truncate(fd));
    }

    /// Test a returned or requested bit.
    pub fn contains(self: *const FdSet, fd: usize) bool {
        return self.words[fd / 64] & (@as(u64, 1) << @truncate(fd)) != 0;
    }
};

/// Sixth pselect6 argument. The kernel signal set is one 64-bit word.
pub const PselectMask = extern struct {
    address: u64,
    size: u64 = @sizeOf(u64),
};

test "pselect6 sets use native words including the top bit" {
    const t = std.testing;
    try t.expectEqual(72, Sys.pselect6);
    try t.expectEqual(16, @sizeOf(PselectMask));
    try t.expectEqual(128, @sizeOf(FdSet));
    var set = FdSet{};
    for ([_]usize{ 0, 63, 64, 1023 }) |fd| set.insert(fd);
    try t.expectEqual(0x8000000000000001, set.words[0]);
    try t.expect(set.contains(64) and set.contains(1023));
    set.remove(63);
    try t.expect(set.contains(0) and !set.contains(63));
}

/// Linux pollfd. Negative descriptors are ignored and only revents is output.
pub const PollFd = extern struct {
    fd: i32 = -1,
    events: u16 = 0,
    revents: u16 = 0,

    /// Errors, hangups and invalid descriptors are independent of interest.
    pub fn result(self: PollFd, ready: u16) u16 {
        if (self.fd < 0) return 0;
        return ready & (self.events | POLLERR | POLLHUP | POLLNVAL);
    }
};

/// POSIX `timespec` structure (`clock_gettime`, `nanosleep`).
pub const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,

    /// Round positive fractions up to one clock unit and saturate long waits.
    pub fn waitMicros(self: Timespec) error{InvalidArgument}!u64 {
        if (self.tv_sec < 0 or self.tv_nsec < 0 or self.tv_nsec >= 1_000_000_000) return error.InvalidArgument;
        return @as(u64, @intCast(self.tv_sec)) *| 1_000_000 +| @as(u64, @intCast(self.tv_nsec + 999)) / 1000;
    }
};

/// Linux 64-bit msghdr. Addresses are user virtual addresses. Explicit
/// padding keeps the layout independent of the host compiler's ABI.
pub const MsgHdr = extern struct {
    msg_name: u64 = 0,
    msg_namelen: u32 = 0,
    _pad0: u32 = 0,
    msg_iov: u64 = 0,
    msg_iovlen: u64 = 0,
    msg_control: u64 = 0,
    msg_controllen: u64 = 0,
    msg_flags: u32 = 0,
    _pad1: u32 = 0,

    /// Borrow a vector table for a synchronous message operation.
    pub fn init(iov: []const IoVec) MsgHdr {
        return .{ .msg_iov = @intFromPtr(iov.ptr), .msg_iovlen = iov.len };
    }
};

/// Linux mmsghdr. Each completed message gets its own byte count.
pub const MMsgHdr = extern struct {
    msg_hdr: MsgHdr = .{},
    msg_len: u32 = 0,
    _pad: u32 = 0,
};

/// POSIX scatter/gather I/O vector.
pub const IoVec = extern struct {
    iov_base: u64 = 0,
    iov_len: u64 = 0,

    /// Borrow a read-only range for writev or sendmsg.
    pub fn input(bytes: []const u8) IoVec {
        return .{ .iov_base = @intFromPtr(bytes.ptr), .iov_len = bytes.len };
    }

    /// Borrow a writable range for readv or recvmsg.
    pub fn output(bytes: []u8) IoVec {
        return input(bytes);
    }
};

/// Linux 64-bit sysinfo layout. Explicit padding avoids exposing kernel
/// stack bytes when copying this record to musl's larger destination.
pub const SysInfo = extern struct {
    uptime: i64 = 0,
    loads: [3]u64 = @splat(0),
    totalram: u64 = 0,
    freeram: u64 = 0,
    sharedram: u64 = 0,
    bufferram: u64 = 0,
    totalswap: u64 = 0,
    freeswap: u64 = 0,
    procs: u16 = 0,
    _pad: [6]u8 = @splat(0),
    totalhigh: u64 = 0,
    freehigh: u64 = 0,
    mem_unit: u32 = 1,
    _tail: u32 = 0,
};

test "64-bit sysinfo carries Linux byte units and no uninitialized padding" {
    const t = std.testing;
    try t.expectEqual(112, @sizeOf(SysInfo));
    try t.expectEqual(80, @offsetOf(SysInfo, "procs"));
    try t.expectEqual(88, @offsetOf(SysInfo, "totalhigh"));
    try t.expectEqual(104, @offsetOf(SysInfo, "mem_unit"));
    const record = SysInfo{};
    for (std.mem.asBytes(&record), 0..) |b, i| try t.expectEqual(@as(u8, @intFromBool(i == 104)), b);
}

/// Linux `utsname` structure populated by `uname` (`6 * 65 = 390` bytes).
pub const UtsName = extern struct {
    sysname: [65]u8 = @splat(0),
    nodename: [65]u8 = @splat(0),
    release: [65]u8 = @splat(0),
    version: [65]u8 = @splat(0),
    machine: [65]u8 = @splat(0),
    domainname: [65]u8 = @splat(0),
};

/// Linux generic 64-bit `stat` wire structure (`fstat`, `fstatat`, 128 bytes).
pub const Stat = extern struct {
    st_dev: u64 = 0,
    st_ino: u64 = 0,
    st_mode: u32 = 0,
    st_nlink: u32 = 1,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    st_rdev: u64 = 0,
    __pad1: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i32 = 4096,
    __pad2: i32 = 0,
    st_blocks: i64 = 0,
    st_atime: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [2]u32 = .{ 0, 0 },
};

/// Explicit Unix timestamp in the 64-bit Linux statx ABI.
pub const StatxTimestamp = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: u32 = 0,
    reserved: i32 = 0,
};

/// Linux 256-byte extended metadata result. Unsupported extensions are zero.
pub const Statx = extern struct {
    stx_mask: u32 = 0,
    stx_blksize: u32 = 0,
    stx_attributes: u64 = 0,
    stx_nlink: u32 = 0,
    stx_uid: u32 = 0,
    stx_gid: u32 = 0,
    stx_mode: u16 = 0,
    spare0: u16 = 0,
    stx_ino: u64 = 0,
    stx_size: u64 = 0,
    stx_blocks: u64 = 0,
    stx_attributes_mask: u64 = 0,
    stx_atime: StatxTimestamp = .{},
    stx_btime: StatxTimestamp = .{},
    stx_ctime: StatxTimestamp = .{},
    stx_mtime: StatxTimestamp = .{},
    stx_rdev_major: u32 = 0,
    stx_rdev_minor: u32 = 0,
    stx_dev_major: u32 = 0,
    stx_dev_minor: u32 = 0,
    stx_mnt_id: u64 = 0,
    reserved: [104]u8 = @splat(0),
};

test "Linux statx fields and timestamp offsets agree with the 64-bit UAPI" {
    const t = std.testing;
    try t.expectEqual(16, @sizeOf(StatxTimestamp));
    try t.expectEqual(256, @sizeOf(Statx));
    try t.expectEqual(28, @offsetOf(Statx, "stx_mode"));
    try t.expectEqual(32, @offsetOf(Statx, "stx_ino"));
    try t.expectEqual(64, @offsetOf(Statx, "stx_atime"));
    try t.expectEqual(80, @offsetOf(Statx, "stx_btime"));
    try t.expectEqual(96, @offsetOf(Statx, "stx_ctime"));
    try t.expectEqual(112, @offsetOf(Statx, "stx_mtime"));
    try t.expectEqual(144, @offsetOf(Statx, "stx_mnt_id"));
}

/// Fixed 19-byte header of Linux `linux_dirent64` followed by a NUL-terminated name.
pub const Dirent64Header = extern struct {
    d_ino: u64 align(1) = 0,
    d_off: i64 align(1) = 0,
    d_reclen: u16 align(1) = 0,
    d_type: u8 align(1) = 0,
};

/// Checked view of a Linux getdents64 record. The caller owns the backing bytes.
pub const Dirent = struct {
    ino: u64,
    kind: u8,
    name: [:0]const u8,

    /// Advances only after validating the entire record, including its name.
    pub fn next(bytes: *[]const u8) error{InvalidRecord}!?Dirent {
        const size = @sizeOf(Dirent64Header);
        if (bytes.len == 0) return null;
        if (bytes.len < size) return error.InvalidRecord;
        const hdr = std.mem.bytesToValue(Dirent64Header, bytes.*[0..size]);
        const len = hdr.d_reclen;
        if (len < size + 2 or len % 8 != 0 or len > bytes.len) return error.InvalidRecord;
        const raw = bytes.*[size..len];
        const end = std.mem.indexOfScalar(u8, raw, 0) orelse return error.InvalidRecord;
        if (end == 0 or std.mem.indexOfScalar(u8, raw[0..end], '/') != null) return error.InvalidRecord;
        bytes.* = bytes.*[len..];
        return .{ .ino = hdr.d_ino, .kind = hdr.d_type, .name = raw[0..end :0] };
    }
};

test "unaligned directory records consume one name and reject malformed lengths and names" {
    const t = std.testing;
    var data: [49]u8 = @splat(0);
    const hdr = Dirent64Header{ .d_reclen = 24, .d_ino = 42, .d_type = DT_DIR };
    @memcpy(data[1..20], std.mem.asBytes(&hdr));
    @memcpy(data[20..23], "bin");
    @memcpy(data[25..], data[1..25]);
    var bytes: []const u8 = data[1..];
    const entry = (try Dirent.next(&bytes)).?;
    try t.expectEqual(42, entry.ino);
    try t.expectEqual(DT_DIR, entry.kind);
    try t.expectEqualStrings("bin", entry.name);
    try t.expectEqualStrings("bin", (try Dirent.next(&bytes)).?.name);
    try t.expect(try Dirent.next(&bytes) == null);
    for (1..24) |n| {
        bytes = data[1..][0..n];
        try t.expectError(error.InvalidRecord, Dirent.next(&bytes));
        try t.expectEqual(n, bytes.len);
    }
    bytes = data[1..25];
    for ([_]u16{ 0, 16, 21, 32 }) |len| {
        var bad = hdr;
        bad.d_reclen = len;
        @memcpy(data[1..20], std.mem.asBytes(&bad));
        try t.expectError(error.InvalidRecord, Dirent.next(&bytes));
    }
    @memcpy(data[1..20], std.mem.asBytes(&hdr));
    for ([_]*const [5]u8{ "abcde", "a/b\x00\x00", "\x00xxxx" }) |raw| {
        @memcpy(data[20..25], raw);
        try t.expectError(error.InvalidRecord, Dirent.next(&bytes));
    }
}

comptime {
    std.debug.assert(@sizeOf(Timeval) == 16);
    std.debug.assert(@sizeOf(InPktInfo) == 12);
    std.debug.assert(@sizeOf(IpMreq) == 8);
    std.debug.assert(@sizeOf(IpMreqn) == 12);
    std.debug.assert(@sizeOf(Ucred) == 12);
    std.debug.assert(@sizeOf(SockAddrUn) == 110);
    std.debug.assert(@offsetOf(SockAddrUn, "sun_path") == 2);
    std.debug.assert(@sizeOf(SockAddrIn) == 16);
    std.debug.assert(@offsetOf(SockAddrIn, "sin_port") == 2);
    std.debug.assert(@offsetOf(SockAddrIn, "sin_addr") == 4);
    std.debug.assert(@sizeOf(Timespec) == 16);
    std.debug.assert(@sizeOf(IoVec) == 16);
    std.debug.assert(@sizeOf(UtsName) == 390);
    std.debug.assert(@sizeOf(Stat) == 128);
    std.debug.assert(@sizeOf(Dirent64Header) == 19);
}

test "Linux IPv4 sockaddr layout and RISC-V socket numbers" {
    const t = std.testing;
    const endpoint = SockAddrIn.init(0x0a2a012a, 0x1234);
    try t.expectEqual(2, endpoint.sin_family);
    try t.expectEqualSlices(u8, "\x12\x34\x0a\x2a\x01\x2a" ++ "\x00\x00\x00\x00\x00\x00\x00\x00", std.mem.asBytes(&endpoint)[2..]);
    try t.expectEqual(0x0a2a012a, endpoint.addressValue());
    try t.expectEqual(0x1234, endpoint.portValue());
    try t.expectEqual(198, Sys.socket);
    try t.expectEqual(200, Sys.bind);
    try t.expectEqual(201, Sys.listen);
    try t.expectEqual(202, Sys.accept);
    try t.expectEqual(242, Sys.accept4);
    try t.expectEqual(203, Sys.connect);
    try t.expectEqual(204, Sys.getsockname);
    try t.expectEqual(205, Sys.getpeername);
    try t.expectEqual(206, Sys.sendto);
    try t.expectEqual(207, Sys.recvfrom);
    try t.expectEqual(208, Sys.setsockopt);
    try t.expectEqual(209, Sys.getsockopt);
    try t.expectEqual(210, Sys.shutdown);
}

test "socket timeouts reject invalid and overflowing timeval inputs" {
    const t = std.testing;
    for ([_]u64{ 0, 1, 999999, 1000001, std.math.maxInt(u64) }) |us| {
        try t.expectEqual(us, try Timeval.fromMicros(us).toMicros());
    }
    for ([_]Timeval{ .{ .tv_sec = -1 }, .{ .tv_usec = -1 }, .{ .tv_usec = 1000000 }, .{ .tv_sec = std.math.maxInt(i64) } }) |v| {
        try t.expectError(error.InvalidArgument, v.toMicros());
    }
}

test "Linux ppoll layout and event selection" {
    const t = std.testing;
    try t.expectEqual(25, Sys.fcntl);
    try t.expectEqual(73, Sys.ppoll);
    try t.expectEqual(8, @sizeOf(PollFd));
    try t.expectEqual(6, @offsetOf(PollFd, "revents"));
    const item = PollFd{ .fd = 0, .events = POLLIN };
    try t.expectEqual(POLLIN | POLLHUP, item.result(POLLIN | POLLOUT | POLLRDHUP | POLLHUP));
    try t.expectEqual(POLLERR | POLLNVAL, item.result(POLLERR | POLLNVAL));
    try t.expectEqual(0, (PollFd{}).result(0xffff));
}

test "ppoll deadlines round up, saturate and reject invalid timespecs" {
    const t = std.testing;
    try t.expectEqual(0, try (Timespec{}).waitMicros());
    try t.expectEqual(1_000_001, try (Timespec{ .tv_sec = 1, .tv_nsec = 1 }).waitMicros());
    try t.expectEqual(std.math.maxInt(u64), try (Timespec{ .tv_sec = std.math.maxInt(i64) }).waitMicros());
    try t.expectError(error.InvalidArgument, (Timespec{ .tv_nsec = 1_000_000_000 }).waitMicros());
    try t.expectError(error.InvalidArgument, (Timespec{ .tv_sec = -1 }).waitMicros());
}

test "Linux 64-bit datagram vectors and message layout" {
    const t = std.testing;
    try t.expectEqual(65, Sys.readv);
    try t.expectEqual(0x4000, MSG_NOSIGNAL);
    try t.expectEqual(211, Sys.sendmsg);
    try t.expectEqual(212, Sys.recvmsg);
    try t.expectEqual(243, Sys.recvmmsg);
    try t.expectEqual(269, Sys.sendmmsg);
    try t.expectEqual(64, @sizeOf(MMsgHdr));
    try t.expectEqual(56, @offsetOf(MMsgHdr, "msg_len"));
    try t.expectEqual(56, @sizeOf(MsgHdr));
    try t.expectEqual(16, @offsetOf(MsgHdr, "msg_iov"));
    try t.expectEqual(40, @offsetOf(MsgHdr, "msg_controllen"));
    try t.expectEqual(48, @offsetOf(MsgHdr, "msg_flags"));
    const vectors = [_]IoVec{ IoVec.input("abc"), IoVec.input("") };
    const header = MsgHdr.init(&vectors);
    try t.expectEqual(2, header.msg_iovlen);
    try t.expectEqual(@intFromPtr(&vectors), header.msg_iov);
}

test "Linux file mapping, durability and rename wire values" {
    const t = std.testing;
    try t.expectEqual(67, Sys.pread64);
    try t.expectEqual(68, Sys.pwrite64);
    try t.expectEqual(226, Sys.mprotect);
    try t.expectEqual(278, Sys.getrandom);
    try t.expectEqual(82, Sys.fsync);
    try t.expectEqual(83, Sys.fdatasync);
    try t.expectEqual(45, Sys.truncate);
    try t.expectEqual(46, Sys.ftruncate);
    try t.expectEqual(227, Sys.msync);
    try t.expectEqual(232, Sys.mincore);
    try t.expectEqual(276, Sys.renameat2);
    try t.expectEqual(4, MS_SYNC);
    try t.expectEqual(1, RENAME_NOREPLACE);
    try t.expectEqual(-18, negErrno(.EXDEV));
}

/// Linux IPv6 socket API (RFC 3493 and RFC 3542).
pub const AF_INET6: u16 = 10;
/// IPv6 option and ancillary data level.
pub const IPPROTO_IPV6: u32 = 41;
/// Per-socket unicast hop limit.
pub const IPV6_UNICAST_HOPS: u32 = 16;
/// Multicast output interface index.
pub const IPV6_MULTICAST_IF: u32 = 17;
/// Separate multicast hop limit.
pub const IPV6_MULTICAST_HOPS: u32 = 18;
/// Request local delivery of outgoing multicast.
pub const IPV6_MULTICAST_LOOP: u32 = 19;
/// Join an IPv6 multicast group on the selected link.
pub const IPV6_JOIN_GROUP: u32 = 20;
/// Leave a multicast group on the selected link.
pub const IPV6_LEAVE_GROUP: u32 = 21;
/// Connected path MTU in bytes.
pub const IPV6_MTU: u32 = 24;
/// Limit this socket to IPv6.
pub const IPV6_V6ONLY: u32 = 26;
/// Include groups joined by other sockets on the link.
pub const IPV6_MULTICAST_ALL: u32 = 29;
/// Request IPv6 address and receiving interface metadata.
pub const IPV6_RECVPKTINFO: u32 = 49;
/// Per-packet source or received destination and interface.
pub const IPV6_PKTINFO: u32 = 50;
/// Request hop limit metadata.
pub const IPV6_RECVHOPLIMIT: u32 = 51;
/// Hop limit control message.
pub const IPV6_HOPLIMIT: u32 = 52;
/// Request traffic class metadata.
pub const IPV6_RECVTCLASS: u32 = 66;
/// Default or per-packet traffic class.
pub const IPV6_TCLASS: u32 = 67;
/// Request the original IPv6 destination and port.
pub const IPV6_RECVORIGDSTADDR: u32 = 74;
/// Full destination address control message.
pub const IPV6_ORIGDSTADDR = IPV6_RECVORIGDSTADDR;

/// Linux sockaddr_in6. The address, port and flow field are in wire order.
pub const SockAddrIn6 = extern struct {
    sin6_family: u16 = AF_INET6,
    sin6_port: u16 = 0,
    sin6_flowinfo: u32 = 0,
    sin6_addr: @import("ipv6.zig").Address = .{},
    sin6_scope_id: u32 = 0,

    /// Encode a host-order port and numeric scope.
    pub fn init(address: @import("ipv6.zig").Address, port: u16, scope: u32) SockAddrIn6 {
        return .{ .sin6_addr = address, .sin6_port = std.mem.nativeToBig(u16, port), .sin6_scope_id = scope };
    }

    /// Read the port in host order.
    pub fn portValue(self: SockAddrIn6) u16 {
        return std.mem.bigToNative(u16, self.sin6_port);
    }
};

/// Linux in6_pktinfo, used for both send and receive.
pub const In6PktInfo = extern struct {
    ipi6_addr: @import("ipv6.zig").Address = .{},
    ipi6_ifindex: u32 = 0,
};

/// Linux ipv6_mreq. Zero selects the default interface.
pub const Ipv6Mreq = extern struct {
    ipv6mr_multiaddr: @import("ipv6.zig").Address,
    ipv6mr_interface: u32 = 0,
};

test "Linux IPv6 names and per-message packet information" {
    const t = std.testing;
    const address = SockAddrIn6.init(.loopback, 0xabcd, 2);
    try t.expectEqual(28, @sizeOf(SockAddrIn6));
    try t.expectEqual(8, @offsetOf(SockAddrIn6, "sin6_addr"));
    try t.expectEqual(24, @offsetOf(SockAddrIn6, "sin6_scope_id"));
    try t.expectEqualStrings("\xab\xcd", std.mem.asBytes(&address)[2..4]);
    try t.expectEqual(0xabcd, address.portValue());
    try t.expectEqual(20, @sizeOf(In6PktInfo));
    try t.expectEqual(20, @sizeOf(Ipv6Mreq));
}

test "Linux splice family and range copy use the generic syscall table" {
    const t = std.testing;
    try t.expectEqual(75, Sys.vmsplice);
    try t.expectEqual(76, Sys.splice);
    try t.expectEqual(77, Sys.tee);
    try t.expectEqual(285, Sys.copy_file_range);
    try t.expectEqual(1031, F_SETPIPE_SZ);
    try t.expectEqual(1032, F_GETPIPE_SZ);
    try t.expectEqual(15, SPLICE_F_MOVE | SPLICE_F_NONBLOCK | SPLICE_F_MORE | SPLICE_F_GIFT);
}

//! Layer 0 syscall numbering shared by the kernel and userspace. All values are immutable.

/// Upstream Linux `riscv64` (`asm-generic/unistd.h`) syscall numbers.
pub const Sys = struct {
    /// Linux getcwd syscall number.
    pub const getcwd: u64 = 17;
    /// Create a pollable 64-bit counter or semaphore.
    pub const eventfd2: u64 = 19;
    /// Create a Linux event poll set.
    pub const epoll_create1: u64 = 20;
    /// Add, modify or delete an open file subscription.
    pub const epoll_ctl: u64 = 21;
    /// Wait for ready subscriptions with a millisecond timeout.
    pub const epoll_pwait: u64 = 22;
    /// Linux dup syscall number.
    pub const dup: u64 = 23;
    /// Linux dup3 syscall number.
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
    /// Linux mkdirat syscall number.
    pub const mkdirat: u64 = 34;
    /// Linux unlinkat syscall number.
    pub const unlinkat: u64 = 35;
    /// Legacy renameat is missing on the RISC-V Linux ABI.
    pub const has_renameat = @import("guest").arch != .riscv64;
    /// Rename without flags on Linux targets providing this call.
    pub const renameat: u64 = 38;
    /// Set the length of an existing file by path.
    pub const truncate: u64 = 45;
    /// Set the length through a writable file descriptor.
    pub const ftruncate: u64 = 46;
    /// Linux chdir syscall number.
    pub const chdir: u64 = 49;
    /// Change working directory using a retained descriptor.
    pub const fchdir: u64 = 50;
    /// Linux openat syscall number.
    pub const openat: u64 = 56;
    /// Linux close syscall number.
    pub const close: u64 = 57;
    /// Linux pipe2 syscall number.
    pub const pipe2: u64 = 59;
    /// Linux getdents64 syscall number.
    pub const getdents64: u64 = 61;
    /// Linux lseek syscall number.
    pub const lseek: u64 = 62;
    /// Linux read syscall number.
    pub const read: u64 = 63;
    /// Linux write syscall number.
    pub const write: u64 = 64;
    /// Scatter one read across multiple output buffers.
    pub const readv: u64 = 65;
    /// Linux writev syscall number.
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
    /// Linux fstatat syscall number.
    pub const fstatat: u64 = 79;
    /// Linux fstat syscall number.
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
    /// Linux exit syscall number.
    pub const exit: u64 = 93;
    /// Linux exit_group syscall number.
    pub const exit_group: u64 = 94;
    /// Wait for selected child transitions and optionally retain their status.
    pub const waitid: u64 = 95;
    /// Linux set_tid_address syscall number.
    pub const set_tid_address: u64 = 96;
    /// Wait, wake or requeue threads on a 32-bit user word.
    pub const futex: u64 = 98;
    /// Register the calling thread's robust mutex list.
    pub const set_robust_list: u64 = 99;
    /// Inspect a robust mutex list registration.
    pub const get_robust_list: u64 = 100;
    /// Linux nanosleep syscall number.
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
    /// Linux clock_gettime syscall number.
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
    /// Linux uname syscall number.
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
    /// Linux getpid syscall number.
    pub const getpid: u64 = 172;
    /// Linux getppid syscall number.
    pub const getppid: u64 = 173;
    /// Real user ID.
    pub const getuid: u64 = 174;
    /// Effective user ID.
    pub const geteuid: u64 = 175;
    /// Real group ID.
    pub const getgid: u64 = 176;
    /// Effective group ID.
    pub const getegid: u64 = 177;
    /// Linux gettid syscall number.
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
    /// Linux brk syscall number.
    pub const brk: u64 = 214;
    /// Linux munmap syscall number.
    pub const munmap: u64 = 215;
    /// Linux clone syscall number.
    pub const clone: u64 = 220;
    /// Linux execve syscall number.
    pub const execve: u64 = 221;
    /// Linux mmap syscall number.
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
    /// Linux wait4 syscall number.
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

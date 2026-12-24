//! Layer 0 syscall numbering shared by the kernel and userspace. All values are immutable.

const tables = @import("std").os.linux.syscalls;
const Numbers = switch (@import("guest").arch) {
    .riscv64 => tables.RiscV64,
    .aarch64 => tables.Arm64,
    .x86_64 => tables.X64,
};

/// Linux syscall numbers selected for the guest, including in host tests.
pub const Sys = struct {
    /// Linux getcwd syscall number.
    pub const getcwd: u64 = @backingInt(Numbers.getcwd);
    /// Create a pollable 64-bit counter or semaphore.
    pub const eventfd2: u64 = @backingInt(Numbers.eventfd2);
    /// Create a Linux event poll set.
    pub const epoll_create1: u64 = @backingInt(Numbers.epoll_create1);
    /// Add, modify or delete an open file subscription.
    pub const epoll_ctl: u64 = @backingInt(Numbers.epoll_ctl);
    /// Wait for ready subscriptions with a millisecond timeout.
    pub const epoll_pwait: u64 = @backingInt(Numbers.epoll_pwait);
    /// Linux dup syscall number.
    pub const dup: u64 = @backingInt(Numbers.dup);
    /// Linux dup3 syscall number.
    pub const dup3: u64 = @backingInt(Numbers.dup3);
    /// Descriptor and open file status operations.
    pub const fcntl: u64 = @backingInt(Numbers.fcntl);
    /// Allocate an anonymous file notification queue.
    pub const inotify_init1: u64 = @backingInt(Numbers.inotify_init1);
    /// Create or update one inode watch.
    pub const inotify_add_watch: u64 = @backingInt(Numbers.inotify_add_watch);
    /// Remove one watch by descriptor.
    pub const inotify_rm_watch: u64 = @backingInt(Numbers.inotify_rm_watch);
    /// Query a device through its descriptor.
    pub const ioctl: u64 = @backingInt(Numbers.ioctl);
    /// Change an advisory whole-file lock on an open description.
    pub const flock: u64 = @backingInt(Numbers.flock);
    /// Linux mkdirat syscall number.
    pub const mkdirat: u64 = @backingInt(Numbers.mkdirat);
    /// Linux linkat syscall number.
    pub const linkat: u64 = @backingInt(Numbers.linkat);
    /// Linux symlinkat syscall number.
    pub const symlinkat: u64 = @backingInt(Numbers.symlinkat);
    /// Linux fchmod syscall number.
    pub const fchmod: u64 = @backingInt(Numbers.fchmod);
    /// Linux fchmodat syscall number.
    pub const fchmodat: u64 = @backingInt(Numbers.fchmodat);
    /// Linux fchmodat2 syscall number.
    pub const fchmodat2: u64 = @backingInt(Numbers.fchmodat2);
    /// Linux faccessat syscall number.
    pub const faccessat: u64 = @backingInt(Numbers.faccessat);
    /// Linux faccessat2 syscall number.
    pub const faccessat2: u64 = @backingInt(Numbers.faccessat2);
    /// Linux unlinkat syscall number.
    pub const unlinkat: u64 = @backingInt(Numbers.unlinkat);
    /// Legacy renameat is missing on the RISC-V Linux ABI.
    pub const has_renameat = @import("guest").arch != .riscv64;
    /// Rename without flags on Linux targets providing this call.
    pub const renameat: u64 = if (has_renameat) @backingInt(Numbers.renameat) else 38;
    /// Set the length of an existing file by path.
    pub const truncate: u64 = @backingInt(Numbers.truncate);
    /// Set the length through a writable file descriptor.
    pub const ftruncate: u64 = @backingInt(Numbers.ftruncate);
    /// Linux chdir syscall number.
    pub const chdir: u64 = @backingInt(Numbers.chdir);
    /// Change working directory using a retained descriptor.
    pub const fchdir: u64 = @backingInt(Numbers.fchdir);
    /// Linux openat syscall number.
    pub const openat: u64 = @backingInt(Numbers.openat);
    /// Linux close syscall number.
    pub const close: u64 = @backingInt(Numbers.close);
    /// Linux pipe2 syscall number.
    pub const pipe2: u64 = @backingInt(Numbers.pipe2);
    /// Linux getdents64 syscall number.
    pub const getdents64: u64 = @backingInt(Numbers.getdents64);
    /// Linux lseek syscall number.
    pub const lseek: u64 = @backingInt(Numbers.lseek);
    /// Linux read syscall number.
    pub const read: u64 = @backingInt(Numbers.read);
    /// Linux write syscall number.
    pub const write: u64 = @backingInt(Numbers.write);
    /// Scatter one read across multiple output buffers.
    pub const readv: u64 = @backingInt(Numbers.readv);
    /// Linux writev syscall number.
    pub const writev: u64 = @backingInt(Numbers.writev);
    /// Read at an explicit file position without advancing the descriptor.
    pub const pread64: u64 = @backingInt(Numbers.pread64);
    /// Write without changing the open description cursor.
    pub const pwrite64: u64 = @backingInt(Numbers.pwrite64);
    /// Read a vector starting at an explicit offset.
    pub const preadv: u64 = @backingInt(Numbers.preadv);
    /// Write a vector starting at an explicit offset.
    pub const pwritev: u64 = @backingInt(Numbers.pwritev);
    /// Transfer a regular file directly to an output descriptor.
    pub const sendfile: u64 = @backingInt(Numbers.sendfile);
    /// Wait for read, write and exception sets with an optional signal mask.
    pub const pselect6: u64 = @backingInt(Numbers.pselect6);
    /// Wait for a set of descriptors with a timespec timeout.
    pub const ppoll: u64 = @backingInt(Numbers.ppoll);
    /// Open or reconfigure a descriptor for queued signals.
    pub const signalfd4: u64 = @backingInt(Numbers.signalfd4);
    /// Transfer a userspace vector to or from a pipe.
    pub const vmsplice: u64 = @backingInt(Numbers.vmsplice);
    /// Move a byte range through at least one pipe.
    pub const splice: u64 = @backingInt(Numbers.splice);
    /// Copy a pipe prefix to a second pipe without consuming input.
    pub const tee: u64 = @backingInt(Numbers.tee);
    /// Read the target of a descriptor or working-directory link.
    pub const readlinkat: u64 = @backingInt(Numbers.readlinkat);
    /// Linux fstatat syscall number.
    pub const fstatat: u64 = @backingInt(Numbers.newfstatat);
    /// Linux fstat syscall number.
    pub const fstat: u64 = @backingInt(Numbers.fstat);
    /// Persist file data and metadata.
    pub const fsync: u64 = @backingInt(Numbers.fsync);
    /// Persist file data and metadata needed for subsequent reads.
    pub const fdatasync: u64 = @backingInt(Numbers.fdatasync);
    /// Open a pollable timer on the selected clock.
    pub const timerfd_create: u64 = @backingInt(Numbers.timerfd_create);
    /// Arm, rearm or disarm a timer descriptor.
    pub const timerfd_settime: u64 = @backingInt(Numbers.timerfd_settime);
    /// Read the interval and time remaining on a timer.
    pub const timerfd_gettime: u64 = @backingInt(Numbers.timerfd_gettime);
    /// Update access and modification times by path or descriptor.
    pub const utimensat: u64 = @backingInt(Numbers.utimensat);
    /// Linux exit syscall number.
    pub const exit: u64 = @backingInt(Numbers.exit);
    /// Linux exit_group syscall number.
    pub const exit_group: u64 = @backingInt(Numbers.exit_group);
    /// Wait for selected child transitions and optionally retain their status.
    pub const waitid: u64 = @backingInt(Numbers.waitid);
    /// Linux set_tid_address syscall number.
    pub const set_tid_address: u64 = @backingInt(Numbers.set_tid_address);
    /// Wait, wake or requeue threads on a 32-bit user word.
    pub const futex: u64 = @backingInt(Numbers.futex);
    /// Wait for one address in a Linux futex vector.
    pub const futex_waitv: u64 = @backingInt(Numbers.futex_waitv);
    /// Register the calling thread's robust mutex list.
    pub const set_robust_list: u64 = @backingInt(Numbers.set_robust_list);
    /// Inspect a robust mutex list registration.
    pub const get_robust_list: u64 = @backingInt(Numbers.get_robust_list);
    /// Linux nanosleep syscall number.
    pub const nanosleep: u64 = @backingInt(Numbers.nanosleep);
    /// Read the process's real, virtual or profiling interval.
    pub const getitimer: u64 = @backingInt(Numbers.getitimer);
    /// Replace a process interval timer.
    pub const setitimer: u64 = @backingInt(Numbers.setitimer);
    /// Allocate a per-process clock timer.
    pub const timer_create: u64 = @backingInt(Numbers.timer_create);
    /// Read a POSIX timer's remaining time and interval.
    pub const timer_gettime: u64 = @backingInt(Numbers.timer_gettime);
    /// Read the last delivered notification's overrun count.
    pub const timer_getoverrun: u64 = @backingInt(Numbers.timer_getoverrun);
    /// Arm or disarm a relative or absolute POSIX timer.
    pub const timer_settime: u64 = @backingInt(Numbers.timer_settime);
    /// Release a timer and discard any queued notification.
    pub const timer_delete: u64 = @backingInt(Numbers.timer_delete);
    /// Linux clock_gettime syscall number.
    pub const clock_gettime: u64 = @backingInt(Numbers.clock_gettime);
    /// Query the effective resolution of a supported clock.
    pub const clock_getres: u64 = @backingInt(Numbers.clock_getres);
    /// Sleep until a relative or absolute clock deadline.
    pub const clock_nanosleep: u64 = @backingInt(Numbers.clock_nanosleep);
    /// Retrieve kernel log records and change console filtering.
    pub const syslog: u64 = @backingInt(Numbers.syslog);
    /// Set a task's static scheduling priority.
    pub const sched_setparam: u64 = @backingInt(Numbers.sched_setparam);
    /// Change a task's scheduling class.
    pub const sched_setscheduler: u64 = @backingInt(Numbers.sched_setscheduler);
    /// Query a task's scheduling class.
    pub const sched_getscheduler: u64 = @backingInt(Numbers.sched_getscheduler);
    /// Read a task's static priority.
    pub const sched_getparam: u64 = @backingInt(Numbers.sched_getparam);
    /// Set the allowed CPUs for one live task.
    pub const sched_setaffinity: u64 = @backingInt(Numbers.sched_setaffinity);
    /// Return the CPU mask of a live task.
    pub const sched_getaffinity: u64 = @backingInt(Numbers.sched_getaffinity);
    /// Let another runnable thread take a turn.
    pub const sched_yield: u64 = @backingInt(Numbers.sched_yield);
    /// Return the highest static priority for a scheduling class.
    pub const sched_get_priority_max: u64 = @backingInt(Numbers.sched_get_priority_max);
    /// Return the lowest static priority for a scheduling class.
    pub const sched_get_priority_min: u64 = @backingInt(Numbers.sched_get_priority_min);
    /// Read a task's time slice.
    pub const sched_rr_get_interval: u64 = @backingInt(Numbers.sched_rr_get_interval);
    /// Send a signal to a process.
    pub const kill: u64 = @backingInt(Numbers.kill);
    /// Send a signal to a thread.
    pub const tkill: u64 = @backingInt(Numbers.tkill);
    /// Send a signal after checking both process and thread IDs.
    pub const tgkill: u64 = @backingInt(Numbers.tgkill);
    /// Query or change the alternate stack.
    pub const sigaltstack: u64 = @backingInt(Numbers.sigaltstack);
    /// Atomically replace the mask and sleep until delivery.
    pub const rt_sigsuspend: u64 = @backingInt(Numbers.rt_sigsuspend);
    /// Query or install a signal disposition.
    pub const rt_sigaction: u64 = @backingInt(Numbers.rt_sigaction);
    /// Query or update the calling thread's signal mask.
    pub const rt_sigprocmask: u64 = @backingInt(Numbers.rt_sigprocmask);
    /// Query pending blocked signals.
    pub const rt_sigpending: u64 = @backingInt(Numbers.rt_sigpending);
    /// Consume one matching signal, optionally with a deadline.
    pub const rt_sigtimedwait: u64 = @backingInt(Numbers.rt_sigtimedwait);
    /// Send a signal carrying an application value.
    pub const rt_sigqueueinfo: u64 = @backingInt(Numbers.rt_sigqueueinfo);
    /// Resume the user context saved by the kernel for a handler.
    pub const rt_sigreturn: u64 = @backingInt(Numbers.rt_sigreturn);
    /// Change nice values by TID, group or user.
    pub const setpriority: u64 = @backingInt(Numbers.setpriority);
    /// Return the largest raw priority among selected threads.
    pub const getpriority: u64 = @backingInt(Numbers.getpriority);
    /// Report process and reaped child times in user clock ticks.
    pub const times: u64 = @backingInt(Numbers.times);
    /// Assign the caller or one of its children to a process group.
    pub const setpgid: u64 = @backingInt(Numbers.setpgid);
    /// Query a process group.
    pub const getpgid: u64 = @backingInt(Numbers.getpgid);
    /// Query a session.
    pub const getsid: u64 = @backingInt(Numbers.getsid);
    /// Start a session with the caller as group and session leader.
    pub const setsid: u64 = @backingInt(Numbers.setsid);
    /// Linux uname syscall number.
    pub const uname: u64 = @backingInt(Numbers.uname);
    /// Query a process limit pair.
    pub const getrlimit: u64 = @backingInt(Numbers.getrlimit);
    /// Replace a process limit pair.
    pub const setrlimit: u64 = @backingInt(Numbers.setrlimit);
    /// Sample current thread, process or collected child resource usage.
    pub const getrusage: u64 = @backingInt(Numbers.getrusage);
    /// Exchange the process creation mask.
    pub const umask: u64 = @backingInt(Numbers.umask);
    /// Return the running CPU and NUMA node.
    pub const getcpu: u64 = @backingInt(Numbers.getcpu);
    /// Read Unix time with an optional legacy UTC timezone record.
    pub const gettimeofday: u64 = @backingInt(Numbers.gettimeofday);
    /// Linux getpid syscall number.
    pub const getpid: u64 = @backingInt(Numbers.getpid);
    /// Linux getppid syscall number.
    pub const getppid: u64 = @backingInt(Numbers.getppid);
    /// Real user ID.
    pub const getuid: u64 = @backingInt(Numbers.getuid);
    /// Effective user ID.
    pub const geteuid: u64 = @backingInt(Numbers.geteuid);
    /// Real group ID.
    pub const getgid: u64 = @backingInt(Numbers.getgid);
    /// Effective group ID.
    pub const getegid: u64 = @backingInt(Numbers.getegid);
    /// Linux gettid syscall number.
    pub const gettid: u64 = @backingInt(Numbers.gettid);
    /// Read Linux uptime, load averages, memory and task totals.
    pub const sysinfo: u64 = @backingInt(Numbers.sysinfo);
    /// Allocate a socket descriptor.
    pub const socket: u64 = @backingInt(Numbers.socket);
    /// Create two connected local sockets and publish both descriptors.
    pub const socketpair: u64 = @backingInt(Numbers.socketpair);
    /// Bind an IPv4 socket to a local address and port.
    pub const bind: u64 = @backingInt(Numbers.bind);
    /// Enable passive TCP opens on a socket.
    pub const listen: u64 = @backingInt(Numbers.listen);
    /// Take the oldest completed connection from a listener.
    pub const accept: u64 = @backingInt(Numbers.accept);
    /// Connect a socket to a remote address.
    pub const connect: u64 = @backingInt(Numbers.connect);
    /// Query the local address of a socket.
    pub const getsockname: u64 = @backingInt(Numbers.getsockname);
    /// Query the default UDP peer or a connected TCP peer.
    pub const getpeername: u64 = @backingInt(Numbers.getpeername);
    /// Send bytes on a stream or one addressed datagram.
    pub const sendto: u64 = @backingInt(Numbers.sendto);
    /// Receive stream data or one datagram with an optional source.
    pub const recvfrom: u64 = @backingInt(Numbers.recvfrom);
    /// Set a socket option.
    pub const setsockopt: u64 = @backingInt(Numbers.setsockopt);
    /// Read a socket option.
    pub const getsockopt: u64 = @backingInt(Numbers.getsockopt);
    /// Disable one or both directions of a connected socket.
    pub const shutdown: u64 = @backingInt(Numbers.shutdown);
    /// Send one message from an array of buffers.
    pub const sendmsg: u64 = @backingInt(Numbers.sendmsg);
    /// Receive a message and publish its result fields.
    pub const recvmsg: u64 = @backingInt(Numbers.recvmsg);
    /// Linux brk syscall number.
    pub const brk: u64 = @backingInt(Numbers.brk);
    /// Linux munmap syscall number.
    pub const munmap: u64 = @backingInt(Numbers.munmap);
    /// Linux extensible process or thread creation.
    pub const clone3: u64 = @backingInt(Numbers.clone3);
    /// Linux clone syscall number.
    pub const clone: u64 = @backingInt(Numbers.clone);
    /// Linux execve syscall number.
    pub const execve: u64 = @backingInt(Numbers.execve);
    /// Linux mmap syscall number.
    pub const mmap: u64 = @backingInt(Numbers.mmap);
    /// Replace the permissions of a mapped page range.
    pub const mprotect: u64 = @backingInt(Numbers.mprotect);
    /// Write modified shared file pages to disk.
    pub const msync: u64 = @backingInt(Numbers.msync);
    /// Query page residency without faulting the input range.
    pub const mincore: u64 = @backingInt(Numbers.mincore);
    /// Queue a signal and payload to a particular thread group member.
    pub const rt_tgsigqueueinfo: u64 = @backingInt(Numbers.rt_tgsigqueueinfo);
    /// Accept a connection with per-descriptor flags.
    pub const accept4: u64 = @backingInt(Numbers.accept4);
    /// Receive several messages with an optional deadline.
    pub const recvmmsg: u64 = @backingInt(Numbers.recvmmsg);
    /// Linux wait4 syscall number.
    pub const wait4: u64 = @backingInt(Numbers.wait4);
    /// Query or exchange process limits.
    pub const prlimit64: u64 = @backingInt(Numbers.prlimit64);
    /// Send several messages and report each byte count.
    pub const sendmmsg: u64 = @backingInt(Numbers.sendmmsg);
    /// Change extended scheduling parameters.
    pub const sched_setattr: u64 = @backingInt(Numbers.sched_setattr);
    /// Query extended scheduling parameters.
    pub const sched_getattr: u64 = @backingInt(Numbers.sched_getattr);
    /// Rename within a mount, optionally rejecting replacement.
    pub const renameat2: u64 = @backingInt(Numbers.renameat2);
    /// Request bytes from the system entropy source.
    pub const getrandom: u64 = @backingInt(Numbers.getrandom);
    /// Copy between regular files with independent optional offsets.
    pub const copy_file_range: u64 = @backingInt(Numbers.copy_file_range);
    /// Positional vector read with per-call flags.
    pub const preadv2: u64 = @backingInt(Numbers.preadv2);
    /// Positional vector write with per-call flags.
    pub const pwritev2: u64 = @backingInt(Numbers.pwritev2);
    /// Read extended file metadata and optional creation time.
    pub const statx: u64 = @backingInt(Numbers.statx);
    /// Wait for ready subscriptions with a timespec timeout.
    pub const epoll_pwait2: u64 = @backingInt(Numbers.epoll_pwait2);
};

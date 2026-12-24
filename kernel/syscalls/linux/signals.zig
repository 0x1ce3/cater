//! Layer 4 Linux signal and sleep syscalls. Snapshot inputs before copyout
//! to support aliases. Only the owning user thread installs a disposition,
//! changes its mask or changes the alternate stack.

const std = @import("std");
const abi = @import("cater_abi").posix;
const neg = abi.negErrno;
const hal = @import("../../hal/hal.zig");
const io_wait = @import("../../core/sched/io_wait.zig");
const time = @import("../../core/time.zig");
const copy = @import("../../memory/usercopy.zig");
const proc = @import("../../process/process.zig");
const signal = proc.signal;
const frames = @import("../../process/signal_return.zig");
const Process = proc.Process;
const Event = @import("../../process/signals.zig").Event;

fn valid(sig: u64) bool {
    return sig > 0 and sig <= abi.SIGRTMAX;
}

/// Marshal Linux signal delivery, masks and per-thread queued sends.
pub fn dispatch(p: *Process, tf: *hal.Trap.TrapFrame, nr: u64, args: [6]u64) ?i64 {
    const space = p.image.space;
    switch (nr) {
        abi.Sys.kill, abi.Sys.tkill, abi.Sys.tgkill, abi.Sys.rt_sigqueueinfo, abi.Sys.rt_tgsigqueueinfo => {
            const group = nr == abi.Sys.tgkill or nr == abi.Sys.rt_tgsigqueueinfo;
            const tid = if (group) args[1] else args[0];
            const sig = if (group) args[2] else args[1];
            if (sig > abi.SIGRTMAX) return neg(.EINVAL);
            if (nr != abi.Sys.kill and (tid == 0 or tid > std.math.maxInt(i32))) return neg(.EINVAL);
            if (group and (args[0] == 0 or args[0] > std.math.maxInt(i32))) return neg(.EINVAL);
            var event = Event{ .sig = @intCast(sig), .sender = p.pid };
            if (nr == abi.Sys.tgkill or nr == abi.Sys.tkill) event.code = -6;
            if (nr == abi.Sys.rt_sigqueueinfo or nr == abi.Sys.rt_tgsigqueueinfo) {
                const info = copy.readUserValue(abi.SigInfo, space, if (group) args[3] else args[2]) catch return neg(.EFAULT);
                if (info.code != -1) return neg(.EPERM);
                event.code = -1;
                event.value = info.value;
            }
            const result = switch (nr) {
                abi.Sys.tgkill, abi.Sys.rt_tgsigqueueinfo => signal.sendThread(@intCast(args[0]), @intCast(tid), event),
                abi.Sys.tkill => signal.sendThread(null, @intCast(tid), event),
                else => signal.send(p, @truncate(@as(i64, @bitCast(tid))), event),
            };
            result catch |err| return switch (err) {
                error.NoProcess => neg(.ESRCH),
                error.PermissionDenied => neg(.EPERM),
                error.WouldBlock => neg(.EAGAIN),
            };
            return 0;
        },
        abi.Sys.sigaltstack => {
            const old = frames.stackAt(p, tf);
            const next = if (args[0] == 0) null else blk: {
                if (old.flags == abi.SS_ONSTACK) return neg(.EPERM);
                const stack = copy.readUserValue(abi.SigStack, space, args[0]) catch return neg(.EFAULT);
                break :blk frames.validateStack(stack) catch |e| return neg(if (e == error.OutOfMemory) .ENOMEM else .EINVAL);
            };
            if (args[1] != 0) copy.writeUserValue(abi.SigStack, space, args[1], &old) catch return neg(.EFAULT);
            if (next) |stack| proc.currentTask().signals.stack = stack;
            return 0;
        },
        abi.Sys.rt_sigaction => {
            if (args[3] != 8 or !valid(args[0])) return neg(.EINVAL);
            const sig: u32 = @intCast(args[0]);
            const next = if (args[1] == 0) null else blk: {
                if (abi.signalBit(sig) & abi.unmaskable != 0) return neg(.EINVAL);
                break :blk copy.readUserValue(abi.SigAction, space, args[1]) catch return neg(.EFAULT);
            };
            const old = signal.getAction(p, sig);
            if (args[2] != 0) copy.writeUserValue(abi.SigAction, space, args[2], &old) catch return neg(.EFAULT);
            if (next) |action| signal.setAction(p, sig, action);
            return 0;
        },
        abi.Sys.rt_sigprocmask => {
            if (args[3] != 8) return neg(.EINVAL);
            const old = proc.currentTask().signals.mask;
            const next = if (args[1] != 0) blk: {
                const set = copy.readUserValue(u64, space, args[1]) catch return neg(.EFAULT);
                break :blk abi.updateSignalMask(old, @truncate(args[0]), set) catch return neg(.EINVAL);
            } else old;
            if (args[2] != 0) copy.writeUserValue(u64, space, args[2], &old) catch return neg(.EFAULT);
            if (next != old) signal.setMask(p, next, false);
            return 0;
        },
        abi.Sys.rt_sigpending => {
            if (args[1] > 8) return neg(.EINVAL);
            const set = signal.pending(p);
            copy.copyToUser(space, args[0], std.mem.asBytes(&set)[0..args[1]]) catch return neg(.EFAULT);
            return 0;
        },
        abi.Sys.rt_sigsuspend => {
            if (args[1] != 8) return neg(.EINVAL);
            const set = copy.readUserValue(u64, space, args[0]) catch return neg(.EFAULT);
            signal.setMask(p, set, true);
            while (true) {
                var key: [1]usize = undefined;
                var waiter = io_wait.Waiter{ .keys = &key };
                defer waiter.cancel();
                waiter.waitInterruptible(std.math.maxInt(u64)) catch return neg(.EINTR);
            }
        },
        abi.Sys.rt_sigtimedwait => {
            if (args[3] != 8) return neg(.EINVAL);
            const set = copy.readUserValue(u64, space, args[0]) catch return neg(.EFAULT);
            const deadline = if (args[2] == 0) std.math.maxInt(u64) else blk: {
                const ts = copy.readUserValue(abi.Timespec, space, args[2]) catch return neg(.EFAULT);
                break :blk time.uptimeUs() +| (ts.waitMicros() catch return neg(.EINVAL));
            };
            const event = signal.takeTimed(p, set, deadline) catch |e| return neg(if (e == error.Interrupted) .EINTR else .EAGAIN);
            if (args[1] != 0) copy.writeUserValue(abi.SigInfo, space, args[1], &event.info()) catch return neg(.EFAULT);
            return event.sig;
        },
        abi.Sys.rt_sigreturn => {
            frames.restore(p, tf);
            return null;
        },
        else => return neg(.ENOSYS),
    }
}

fn interruptedSleep(p: *Process, flags: u64, remaining: u64, us: u64) i64 {
    if (flags == 0 and remaining != 0) {
        const left = abi.Timespec{ .tv_sec = @intCast(us / 1_000_000), .tv_nsec = @intCast(us % 1_000_000 * 1000) };
        copy.writeUserValue(abi.Timespec, p.image.space, remaining, &left) catch return neg(.EFAULT);
    }
    return neg(.EINTR);
}

/// Sleep on an elapsed or CPU clock. Publish a remainder only for an
/// interrupted relative sleep, in the same clock domain as the request.
pub fn sleep(p: *Process, clock: u64, flags: u64, request: u64, remaining: u64) i64 {
    if (flags > 1) return neg(.EINVAL);
    const ts = copy.readUserValue(abi.Timespec, p.image.space, request) catch return neg(.EFAULT);
    const duration = ts.waitMicros() catch return neg(.EINVAL);
    if (clock != abi.CLOCK_MONOTONIC and clock != abi.CLOCK_REALTIME and clock != abi.CLOCK_BOOTTIME) {
        var left: u64 = 0;
        proc.timers.sleepCpu(p, @truncate(clock), flags == 1, duration, &left) catch |err| return switch (err) {
            error.Interrupted => interruptedSleep(p, flags, remaining, left),
            error.InvalidArgument => neg(.EINVAL),
        };
        return 0;
    }
    const deadline = if (flags != 1)
        time.uptimeUs() +| duration
    else if (clock == abi.CLOCK_REALTIME)
        time.deadlineUs(duration)
    else
        duration;
    while (time.uptimeUs() < deadline) {
        var key: [1]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &key };
        defer waiter.cancel();
        waiter.waitInterruptible(deadline) catch {
            waiter.cancel();
            if (signal.resumeTimedWait(p)) continue;
            return interruptedSleep(p, flags, remaining, deadline -| time.uptimeUs());
        };
    }
    return 0;
}

/// Record only restartable calls with no committed bytes. The actual
/// handler disposition is selected later, under the process lock.
pub fn finish(p: *Process, nr: u64, args: [6]u64, result: i64) void {
    const masked_wait = switch (nr) {
        abi.Sys.ppoll, abi.Sys.pselect6, abi.Sys.epoll_pwait, abi.Sys.epoll_pwait2 => true,
        else => false,
    };
    if (masked_wait and result != neg(.EINTR)) {
        // A readiness result or error ends the temporary mask immediately.
        // An interrupted wait saves the original mask in its signal frame.
        if (proc.currentTask().signals.restore_mask) |mask| {
            proc.currentTask().signals.restore_mask = null;
            signal.setMask(p, mask, false);
        }
    }
    if (result == neg(.EINTR)) {
        switch (nr) {
            abi.Sys.read, abi.Sys.readv, abi.Sys.accept, abi.Sys.accept4, abi.Sys.recvfrom, abi.Sys.recvmsg => {
                // Replaying a timed receive would grant a second full timeout.
                const file = p.fd_table.getRetained(@intCast(args[0])) catch return;
                defer file.release();
                if (@import("../../net/socket/mod.zig").Socket.fromFile(file)) |socket| {
                    if (socket.receive_timeout.load(.monotonic) != 0) return;
                }
                proc.currentTask().restart_arg = args[0];
            },
            // Replaying a vector preserves the absolute timeout.
            abi.Sys.futex_waitv => proc.currentTask().restart_arg = args[0],
            abi.Sys.futex => {
                // Restart unbounded waits without extending any timeout.
                if (args[3] == 0) proc.currentTask().restart_arg = args[0];
            },
            abi.Sys.write, abi.Sys.writev, abi.Sys.sendto, abi.Sys.sendmsg, abi.Sys.connect => {
                const file = p.fd_table.getRetained(@intCast(args[0])) catch return;
                defer file.release();
                if (@import("../../net/socket/mod.zig").Socket.fromFile(file)) |socket| {
                    if (socket.send_timeout.load(.monotonic) != 0) return;
                }
                proc.currentTask().restart_arg = args[0];
            },
            // Only the blocking READ action can be interrupted.
            abi.Sys.syslog => proc.currentTask().restart_arg = args[0],
            abi.Sys.ioctl, abi.Sys.wait4, abi.Sys.waitid, abi.Sys.vmsplice, abi.Sys.flock, abi.Sys.fcntl => proc.currentTask().restart_arg = args[0],
            else => {},
        }
    }
    if (result != neg(.EPIPE)) return;
    const flags = switch (nr) {
        abi.Sys.write, abi.Sys.writev, abi.Sys.sendfile, abi.Sys.splice, abi.Sys.tee, abi.Sys.vmsplice => 0,
        abi.Sys.sendto, abi.Sys.sendmmsg => args[3],
        abi.Sys.sendmsg => args[2],
        else => return,
    };
    if (flags & abi.MSG_NOSIGNAL == 0) {
        signal.sendThread(p.pid, proc.currentTask().tid, .{ .sig = abi.SIGPIPE, .sender = p.pid }) catch {};
    }
}

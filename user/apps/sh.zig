//! Interactive Cater U-mode Shell (`/bin/sh`).
//!
//! The shell owns a foreground group and a bounded table of background
//! jobs. A pipeline redirects only its final stdout.
//! External programs install their own descriptors after fork. Built-ins
//! temporarily save stdout and restore it before printing the next prompt.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;

const parser = @import("shell_parser.zig");
const Output = parser.Output;
const Builtin = enum { exit, help, jobs, fg, bg, wait, kill, pwd, cd, mkdir, rmdir, rm, mv, sync, sysinfo, clear, poweroff };

/// Keep interactive job control here. Scripts use the pinned ash applet
/// so callers of /bin/sh -c get shell expansion, positional arguments and
/// the command's exit status on the original descriptors.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len > 1 and mem.eql(u8, args[1], "-c")) {
        if (args.len < 3) {
            cater.io.writeAll(2, "sh: -c requires a command\n");
            return 2;
        }
        var argv: [32:null]?[*:0]const u8 = @splat(null);
        if (args.len > argv.len) return 2;
        argv[0] = "sh";
        for (args[1..], 1..) |arg, i| argv[i] = arg.ptr;
        const rc = cater.posix.execve("/bin/busybox", &argv, env);
        cater.io.eprint("sh: cannot run ash ({d})\n", .{rc});
        return 126;
    }
    var line_buf: [parser.max_line]u8 = undefined;
    var cwd_buf: [4096]u8 = undefined;

    var manager: @import("shell_jobs.zig").Manager = .{};
    manager.start() catch |err| {
        cater.io.eprint("sh: job control setup failed ({s})\n", .{@errorName(err)});
        return 1;
    };
    defer manager.finish();
    while (true) {
        const cwd_len = cater.posix.getcwd(&cwd_buf);
        const cwd_str: []const u8 = if (cwd_len > 1) cwd_buf[0..@intCast(cwd_len - 1)] else "?";
        if (manager.shell != 0) {
            cater.io.writeAll(1, "cater:");
            cater.io.writeAll(1, cwd_str);
            cater.io.writeAll(1, "$ ");
        }

        const raw_line = manager.readLine(&line_buf) orelse return 0;
        const line = mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;

        var storage: [parser.max_line + 1]u8 = undefined;
        const parsed = parser.parse(line, &storage) catch |err| {
            switch (err) {
                error.UnclosedQuote => cater.io.eprint("sh: unclosed quote\n", .{}),
                error.TooManyArguments => cater.io.eprint("sh: too many arguments\n", .{}),
                error.TooManyStages => cater.io.eprint("sh: at most {d} commands per pipeline\n", .{parser.max_stages}),
                else => cater.io.eprint("sh: expected command [| command ...] [> file or >> file] [&]\n", .{}),
            }
            continue;
        };
        const output = parsed.output;
        const tokens = parsed.stages[0].args();
        const argc = tokens.len;
        const maybe_cmd = if (parsed.count == 1) std.meta.stringToEnum(Builtin, tokens[0]) else null;
        const cmd = maybe_cmd orelse {
            manager.launch(line, &parsed, execCommandOrDie) catch |err|
                cater.io.eprint("sh: cannot launch job ({s})\n", .{@errorName(err)});
            continue;
        };
        if (parsed.background) {
            cater.io.eprint("sh: shell built-ins cannot run in the background\n", .{});
            continue;
        }

        var saved: i32 = -1;
        if (output) |target| {
            saved = @intCast(cater.posix.dup(1));
            if (saved < 0) {
                cater.io.eprint("sh: cannot save stdout\n", .{});
                continue;
            }
            if (!installOutput(target)) {
                _ = cater.posix.close(saved);
                continue;
            }
        }
        defer if (saved >= 0) {
            _ = cater.posix.dup3(saved, 1, 0);
            _ = cater.posix.close(saved);
        };

        switch (cmd) {
            .exit => return 0,
            .jobs, .fg, .bg, .wait, .kill => manager.builtin(tokens) catch |err|
                cater.io.eprint("sh: {s}: {s}\n", .{ tokens[0], switch (err) {
                    error.ExpectedJob, error.NoSuchJob => "expected an existing job such as %1",
                    error.Usage => "invalid arguments (see help)",
                    error.ExpectedPid => "expected a positive PID or %job",
                    error.InvalidSignal => "unknown signal",
                    error.AlreadyRunning => "job is already running",
                    error.Interrupted => "interrupted",
                    else => @errorName(err),
                } }),
            .help => cater.io.writeAll(
                1,
                "Built-ins: help, cd [dir], pwd, mkdir dir, rmdir dir, rm file\n" ++
                    "           mv [-n] old new, sync path, sysinfo, clear, poweroff, exit\n" ++
                    "Pipes:     command [| command ...] [> file or >> file], up to 8 commands\n" ++
                    "Jobs:      command &, jobs, fg [%job], bg [%job], wait [%job], kill [-SIGNAL] %job|pid\n" ++
                    "Terminal:  tty [-s|-v|-a], busybox stty -a, Ctrl-C interrupts, Ctrl-Z stops, Ctrl-D ends input\n" ++
                    "Recording: script [-aqef] [-t timing] [-c command] [output] [-- program args...], scriptreplay [--check] timing [output]\n" ++
                    "Commands:  ls, cat, tee, flock, lslocks, inotify, tail, dmesg, logger, syslogd, svc, ln, chmod, readlink, fdcat, cp, cmp, find, mmap, truncate, echo, threads, events, timeout, time, date, stat, touch, prlimit, ps, pfiles, top, free, uptime, vmstat, taskset, nice, renice, chrt, setsid, lspci, irqstat, netinfo, netstat, nslookup, ping, httpget, tcp, echod, udp, udpechod, muxd\n" ++
                    "UDP:       udp [-6] [--info] [--ttl hops] [--tos class] host port message [timeout-ms]\n" ++
                    "IPv6:      netinfo -6, netstat -6t, ping -6 ::1, nslookup -6 host, udp -6 --listen --info ff02::123%lo 4000\n" ++
                    "Streams:   tcp [-6] [--bench] host port ..., httpget http://[::1]:8080/, echod [-6] [--fork], udpechod [-6], muxd [-6|--dual]\n" ++
                    "Services:  svc status [name], svc start|stop|restart|wait name\n" ++
                    "           svc enable|disable|ready name, svc check|apply file, svc reload\n" ++
                    "Logs:      dmesg [-w|-W] [-l levels], logger [-k] [-p priority] text, syslogd [-O file] [-s KiB] [-b copies]\n" ++
                    "Watches:   inotify [-v] [-e events] [-n count] [-t idle] path, tail [-n lines|-c bytes] [-f|-F] [file]\n" ++
                    "Locks:     flock [-s|-x] [-n|-w duration] [--fcntl] path command, lslocks [-b] [-p pid] [-i inode]\n" ++
                    "Events:    events [samples [period-ms]], timeout [--cpu] [-g] [-v] [-k grace] duration command [args...]\n" ++
                    "Files:     ln [-sfT] [-L|-P] TARGET LINK, chmod MODE PATH..., readlink PATH\n" ++
                    "Files:     ls [-lduc], cp [-rnpP], stat [-L] [-c FORMAT] FILE..., touch [-acmh] [-d TIME | -r REF] FILE...\n" ++
                    "Clock:     date [-u] [-I] [--rtc | -d TIME | -r FILE] [+FORMAT], busybox hwclock -ru\n" ++
                    "Monitor:   top [-b1m] [-n count] [-d delay] [-p pid] [-l rows], free [-b|-k|-m|-h], uptime [-p], vmstat [delay [count]]\n" ++
                    "Procfs:    pfiles [-v] [pid], cat /proc/self/status, ls /proc/1/task\n" ++
                    "Processes: ps [-t] [-m|-L] [-p pid | -g pgid | -s sid], setsid [-f] [-w] command [args...]\n" ++
                    "Scheduling: nice [-n N] command, renice N [-p|-g|-u] ID, chrt -p TID, chrt -b 0 command\n" ++
                    "Affinity:  taskset [-c] MASK command [args...], taskset -p [-ac] [MASK] TID\n" ++
                    "Timing:    time [-p|-v] command [args...]\n" ++
                    "Limits:    prlimit [-p PID] [--nofile], prlimit --cpu=soft:hard command [args...]\n" ++
                    "Probes:    musl-test or dynamic-test --eventfd|--timerfd|--epoll|--epoll-wait|--pselect|--signalfd\n" ++
                    "Linux:     musl-test [--signals|--entropy|--threads|--futex|--lifecycle], busybox sh -c 'command', busybox echo|cat|ls|cp [args]\n" ++
                    "Dynamic:   dynamic-test [--threads|--futex|--lifecycle], /usr/bin/busybox sh -c 'command'\n" ++
                    "Usage:     cmd1 | cmd2, cmd > file, cmd >> file\n" ++
                    "Example:   echo hello > \"/data/my notes.txt\"\n",
            ),
            .pwd => {
                cater.io.writeAll(1, cwd_str);
                cater.io.writeAll(1, "\n");
            },
            .cd => {
                if (argc > 2) {
                    cater.io.eprint("usage: cd [dir]\n", .{});
                    continue;
                }
                const dest: [:0]const u8 = if (argc > 1) tokens[1] else "/";
                const rc = cater.posix.chdir(dest.ptr);
                if (rc < 0) pathError("cd", dest, rc);
            },
            .mv => {
                const exclusive = argc == 4 and std.mem.eql(u8, tokens[1], "-n");
                if (argc != 3 and !exclusive) {
                    cater.io.eprint("usage: mv [-n] old new\n", .{});
                    continue;
                }
                const old = tokens[argc - 2];
                const new = tokens[argc - 1];
                const rc = cater.posix.renameat2(posix.AT_FDCWD, old.ptr, posix.AT_FDCWD, new.ptr, if (exclusive) posix.RENAME_NOREPLACE else 0);
                if (rc < 0) pathError("mv", if (rc == posix.negErrno(.ENOENT)) old else new, rc);
            },
            .sync => {
                if (argc != 2) {
                    cater.io.eprint("usage: sync path\n", .{});
                    continue;
                }
                const fd = cater.posix.open(tokens[1].ptr, posix.O_RDONLY, 0);
                if (fd < 0) {
                    pathError("sync", tokens[1], fd);
                    continue;
                }
                defer _ = cater.posix.close(@intCast(fd));
                const rc = cater.posix.fsync(@intCast(fd));
                if (rc < 0) pathError("sync", tokens[1], rc);
            },
            .mkdir, .rmdir, .rm => {
                if (argc != 2) {
                    const arg = if (cmd == .rm) "file" else "dir";
                    cater.io.eprint("usage: {s} {s}\n", .{ tokens[0], arg });
                    continue;
                }
                const rc = switch (cmd) {
                    .mkdir => cater.posix.mkdir(tokens[1].ptr, 0o755),
                    .rmdir => cater.posix.unlink(tokens[1].ptr, posix.AT_REMOVEDIR),
                    .rm => cater.posix.unlink(tokens[1].ptr, 0),
                    else => unreachable,
                };
                if (rc < 0) pathError(tokens[0], tokens[1], rc);
            },
            .sysinfo => runSysInfo(),
            .clear => cater.io.writeAll(1, "\x1b[2J\x1b[H"),
            .poweroff => {
                cater.io.writeAll(1, "Powering off Cater...\n");
                if (args.len == 2 and mem.eql(u8, args[1], "--init")) return @import("service_policy.zig").poweroff_status;
                cater.native.debugPoweroff(0);
            },
        }
    }
}

fn pathError(command: []const u8, path: []const u8, rc: i64) void {
    const reason: []const u8 = switch (rc) {
        posix.negErrno(.ENOENT) => "no such file or directory",
        posix.negErrno(.EEXIST) => "already exists",
        posix.negErrno(.ENOTDIR) => "not a directory",
        posix.negErrno(.EISDIR) => "is a directory",
        posix.negErrno(.ENOTEMPTY) => "directory not empty",
        posix.negErrno(.EXDEV) => "different filesystems",
        posix.negErrno(.EOPNOTSUPP) => "unsupported operation",
        posix.negErrno(.EIO) => "device I/O error",
        posix.negErrno(.EBUSY) => "in use",
        posix.negErrno(.ENAMETOOLONG) => "name too long",
        posix.negErrno(.EINVAL) => "invalid path",
        posix.negErrno(.ENOSPC) => "disk full",
        posix.negErrno(.EROFS) => "read-only filesystem",
        else => "operation failed",
    };
    cater.io.eprint("{s}: {s}: {s} ({d})\n", .{ command, path, reason, rc });
}

fn installOutput(target: Output) bool {
    const flags = posix.O_WRONLY | posix.O_CREAT | (if (target.append) posix.O_APPEND else posix.O_TRUNC);
    const fd: i32 = @intCast(cater.posix.open(target.path.ptr, flags, 0o644));
    if (fd < 0) {
        pathError("sh: cannot open", target.path, fd);
        return false;
    }
    if (fd == 1) return true;
    defer _ = cater.posix.close(fd);
    if (cater.posix.dup3(fd, 1, 0) < 0) {
        cater.io.eprint("sh: cannot redirect stdout\n", .{});
        return false;
    }
    return true;
}

fn runSysInfo() void {
    var info: cater.abi.native.SysInfo = .{};
    const rc = cater.native.sysInfo(&info);
    if (rc < 0) {
        cater.io.eprint("sysinfo: native syscall failed ({d})\n", .{rc});
        return;
    }
    const free_mib = (info.free_frames * 4096) / (1024 * 1024);
    const total_mib = (info.total_frames * 4096) / (1024 * 1024);
    cater.io.print(
        "Cater Kernel v{d}.{d} | CPUs: {d}/{d} online | RAM: {d}/{d} MiB free | Procs: {d} | Uptime: {d} ms\n",
        .{
            info.version_major,
            info.version_minor,
            info.online_cpus,
            info.cpu_count,
            free_mib,
            total_mib,
            info.active_processes,
            info.uptime_us / 1000,
        },
    );
}

fn execCommandOrDie(args: []const [:0]const u8, output: ?Output) noreturn {
    if (output) |target| {
        if (!installOutput(target)) cater.posix.exitGroup(1);
    }
    const envp = [_:null]?[*:0]const u8{ "PATH=/bin", "TERM=ansi" };
    const result = cater.command.exec(args, &envp);
    if (result == posix.negErrno(.EACCES)) {
        cater.io.eprint("sh: permission denied: {s}\n", .{args[0]});
        cater.posix.exitGroup(126);
    }
    if (result == posix.negErrno(.ENOEXEC)) {
        cater.io.eprint("sh: cannot execute {s} (invalid format or wrong architecture)\n", .{args[0]});
        cater.posix.exitGroup(126);
    }
    if (result == posix.negErrno(.ENAMETOOLONG)) {
        cater.io.eprint("sh: command name too long\n", .{});
        cater.posix.exitGroup(127);
    }
    cater.io.eprint("sh: command not found: {s}\n", .{args[0]});
    cater.posix.exitGroup(127);
}

//! Interactive Cater U-mode Shell (`/bin/sh`).
//!
//! Runs commands and single-stage pipelines with optional stdout redirection.
//! External programs install their own descriptors after fork. Built-ins
//! temporarily save stdout and restore it before printing the next prompt.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;

const parser = @import("shell_parser.zig");
const Output = parser.Output;
const Builtin = enum { exit, help, pwd, cd, mkdir, rmdir, rm, mv, sync, sysinfo, clear, poweroff };

/// Interactive shell entry point.
pub fn main(_: []const [:0]const u8) u8 {
    var line_buf: [parser.max_line]u8 = undefined;
    var cwd_buf: [4096]u8 = undefined;

    while (true) {
        const cwd_len = cater.posix.getcwd(&cwd_buf);
        const cwd_str: []const u8 = if (cwd_len > 1) cwd_buf[0..@intCast(cwd_len - 1)] else "?";
        cater.io.writeAll(1, "cater:");
        cater.io.writeAll(1, cwd_str);
        cater.io.writeAll(1, "$ ");

        const raw_line = cater.io.readLine(&line_buf) orelse return 0;
        const line = mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;

        var storage: [parser.max_line + 1]u8 = undefined;
        const parsed = parser.parse(line, &storage) catch |err| {
            switch (err) {
                error.UnclosedQuote => cater.io.eprint("sh: unclosed quote\n", .{}),
                error.TooManyArguments => cater.io.eprint("sh: too many arguments\n", .{}),
                else => cater.io.eprint("sh: expected command [| command] [> file or >> file]\n", .{}),
            }
            continue;
        };
        const output = parsed.output;
        const tokens = parsed.left.args();
        const argc = tokens.len;
        if (parsed.right.count != 0) {
            runPipeline(tokens, parsed.right.args(), output);
            continue;
        }

        const cmd = std.meta.stringToEnum(Builtin, tokens[0]) orelse {
            runExternal(tokens, output);
            continue;
        };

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
            .help => cater.io.writeAll(
                1,
                "Built-ins: help, cd [dir], pwd, mkdir dir, rmdir dir, rm file\n" ++
                    "           mv [-n] old new, sync path, sysinfo, clear, poweroff, exit\n" ++
                    "Commands:  ls, cat, fdcat, cp, cmp, find, mmap, truncate, echo, threads, events, lspci, netinfo, netstat, nslookup, ping, httpget, tcp, echod, udp, udpechod, muxd\n" ++
                    "UDP:       udp [--info] [--ttl 1-255] [--tos 0-255] host port message [timeout-ms]\n" ++
                    "Events:    events [samples [period-ms]], musl-test or dynamic-test --eventfd|--timerfd|--epoll|--epoll-wait\n" ++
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

fn runExternal(args: []const [:0]const u8, output: ?Output) void {
    const pid = cater.posix.fork();
    if (pid < 0) {
        cater.io.eprint("sh: fork failed ({d})\n", .{pid});
        return;
    }
    if (pid == 0) {
        execCommandOrDie(args, output);
    }

    var wstatus: i32 = 0;
    _ = cater.posix.wait4(@intCast(pid), &wstatus, 0);
    const sig = wstatus & 0x7F;
    if (sig != 0) {
        cater.io.eprint("sh: process {d} terminated by signal {d}\n", .{ pid, sig });
    }
}

fn runPipeline(left: []const [:0]const u8, right: []const [:0]const u8, output: ?Output) void {
    var fds: [2]i32 = .{ -1, -1 };
    if (cater.posix.pipe2(&fds, 0) < 0) {
        cater.io.eprint("sh: pipe2 failed\n", .{});
        return;
    }

    const left_pid = cater.posix.fork();
    if (left_pid == 0) {
        _ = cater.posix.dup3(fds[1], 1, 0);
        _ = cater.posix.close(fds[0]);
        _ = cater.posix.close(fds[1]);
        execCommandOrDie(left, null);
    }

    const right_pid = cater.posix.fork();
    if (right_pid == 0) {
        _ = cater.posix.dup3(fds[0], 0, 0);
        _ = cater.posix.close(fds[0]);
        _ = cater.posix.close(fds[1]);
        execCommandOrDie(right, output);
    }

    _ = cater.posix.close(fds[0]);
    _ = cater.posix.close(fds[1]);

    var st: i32 = 0;
    if (left_pid > 0) _ = cater.posix.wait4(@intCast(left_pid), &st, 0);
    if (right_pid > 0) _ = cater.posix.wait4(@intCast(right_pid), &st, 0);
}

fn execCommandOrDie(args: []const [:0]const u8, output: ?Output) noreturn {
    if (output) |target| {
        if (!installOutput(target)) cater.posix.exitGroup(1);
    }
    var path_buf: [128]u8 = undefined;
    const exec_path: [*:0]const u8 = if (mem.indexOfScalar(u8, args[0], '/') != null)
        args[0].ptr
    else blk: {
        const prefix = "/bin/";
        if (prefix.len + args[0].len + 1 > path_buf.len) {
            cater.io.eprint("sh: command name too long\n", .{});
            cater.posix.exitGroup(127);
        }
        @memcpy(path_buf[0..prefix.len], prefix);
        @memcpy(path_buf[prefix.len .. prefix.len + args[0].len], args[0]);
        path_buf[prefix.len + args[0].len] = 0;
        break :blk @ptrCast(&path_buf);
    };

    var argv_ptrs: [parser.max_args + 1]?[*:0]const u8 = @splat(null);
    for (args, 0..) |a, i| argv_ptrs[i] = a.ptr;
    const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };

    _ = cater.posix.execve(exec_path, @ptrCast(&argv_ptrs), &envp);
    cater.io.eprint("sh: command not found: {s}\n", .{args[0]});
    cater.posix.exitGroup(127);
}

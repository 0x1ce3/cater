//! Interactive Cater U-mode Shell (`/bin/sh`).
//!
//! Runs commands and single-stage pipelines with optional stdout redirection.
//! External programs install their own descriptors after fork. Built-ins
//! temporarily save stdout and restore it before printing the next prompt.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;

const max_tokens: usize = 16;
const Builtin = enum { exit, help, pwd, cd, rm, sysinfo, clear, poweroff };

/// Interactive shell entry point.
pub fn main(_: []const [:0]const u8) u8 {
    var line_buf: [256]u8 = undefined;
    var cwd_buf: [256]u8 = undefined;

    while (true) {
        const cwd_len = cater.posix.getcwd(&cwd_buf);
        const cwd_str: []const u8 = if (cwd_len > 1) cwd_buf[0..@intCast(cwd_len - 1)] else "/";
        cater.io.print("cater:{s}$ ", .{cwd_str});

        const raw_line = cater.io.readLine(&line_buf) orelse return 0;
        var line = mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;

        var path_buf: [256]u8 = undefined;
        var output: ?Output = null;
        if (mem.indexOfScalar(u8, line, '>')) |idx| {
            const append = mem.startsWith(u8, line[idx..], ">>");
            const start = idx + @as(usize, if (append) 2 else 1);
            const path = mem.trim(u8, line[start..], " \t");
            line = mem.trimEnd(u8, line[0..idx], " \t");
            if (line.len == 0 or path.len == 0 or mem.indexOfAny(u8, path, " \t|>") != null) {
                cater.io.eprint("sh: expected command > file or command >> file\n", .{});
                continue;
            }
            @memcpy(path_buf[0..path.len], path);
            path_buf[path.len] = 0;
            output = .{ .path = path_buf[0..path.len :0], .append = append };
        }

        if (mem.indexOfScalar(u8, line, '|')) |pipe_idx| {
            const left = mem.trim(u8, line[0..pipe_idx], " \t");
            const right = mem.trim(u8, line[pipe_idx + 1 ..], " \t");
            if (left.len == 0 or right.len == 0 or mem.indexOfScalar(u8, right, '|') != null) {
                cater.io.eprint("sh: invalid pipe syntax\n", .{});
                continue;
            }
            runPipeline(left, right, output);
            continue;
        }

        var token_buf: [256]u8 = undefined;
        var tokens: [max_tokens][:0]const u8 = undefined;
        const argc = tokenize(line, &token_buf, &tokens);
        if (argc == 0) continue;

        const cmd = std.meta.stringToEnum(Builtin, tokens[0]) orelse {
            runExternal(tokens[0..argc], output);
            continue;
        };

        var saved: i32 = -1;
        if (output) |target| {
            saved = @intCast(cater.posix.dup(1));
            if (saved < 0) {
                cater.io.eprint("sh: cannot save stdout\n", .{});
                continue;
            }
            if (!target.install()) {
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
                "Built-ins: help, cd [dir], pwd, rm file, sysinfo, clear, poweroff, exit\n" ++
                    "Commands:  ls, cat, echo\n" ++
                    "Usage:     cmd1 | cmd2, cmd > file, cmd >> file\n",
            ),
            .pwd => cater.io.print("{s}\n", .{cwd_str}),
            .cd => {
                const dest: [:0]const u8 = if (argc > 1) tokens[1] else "/";
                const rc = cater.posix.chdir(dest.ptr);
                if (rc < 0) cater.io.eprint("cd: {s}: error ({d})\n", .{ dest, rc });
            },
            .rm => {
                if (argc != 2) {
                    cater.io.eprint("usage: rm file\n", .{});
                    continue;
                }
                const rc = cater.posix.unlink(tokens[1].ptr, 0);
                if (rc < 0) cater.io.eprint("rm: {s}: error ({d})\n", .{ tokens[1], rc });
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

const Output = struct {
    path: [:0]const u8,
    append: bool,

    fn install(self: Output) bool {
        const flags = posix.O_WRONLY | posix.O_CREAT | (if (self.append) posix.O_APPEND else posix.O_TRUNC);
        const fd: i32 = @intCast(cater.posix.open(self.path.ptr, flags, 0o644));
        if (fd < 0) {
            cater.io.eprint("sh: cannot open {s} ({d})\n", .{ self.path, fd });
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
};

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

fn runPipeline(left_str: []const u8, right_str: []const u8, output: ?Output) void {
    var left_buf: [256]u8 = undefined;
    var left_toks: [max_tokens][:0]const u8 = undefined;
    const left_argc = tokenize(left_str, &left_buf, &left_toks);

    var right_buf: [256]u8 = undefined;
    var right_toks: [max_tokens][:0]const u8 = undefined;
    const right_argc = tokenize(right_str, &right_buf, &right_toks);

    if (left_argc == 0 or right_argc == 0) return;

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
        execCommandOrDie(left_toks[0..left_argc], null);
    }

    const right_pid = cater.posix.fork();
    if (right_pid == 0) {
        _ = cater.posix.dup3(fds[0], 0, 0);
        _ = cater.posix.close(fds[0]);
        _ = cater.posix.close(fds[1]);
        execCommandOrDie(right_toks[0..right_argc], output);
    }

    _ = cater.posix.close(fds[0]);
    _ = cater.posix.close(fds[1]);

    var st: i32 = 0;
    if (left_pid > 0) _ = cater.posix.wait4(@intCast(left_pid), &st, 0);
    if (right_pid > 0) _ = cater.posix.wait4(@intCast(right_pid), &st, 0);
}

fn execCommandOrDie(args: []const [:0]const u8, output: ?Output) noreturn {
    if (output) |target| {
        if (!target.install()) cater.posix.exitGroup(1);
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

    var argv_ptrs: [max_tokens + 1]?[*:0]const u8 = @splat(null);
    for (args, 0..) |a, i| argv_ptrs[i] = a.ptr;
    const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };

    _ = cater.posix.execve(exec_path, @ptrCast(&argv_ptrs), &envp);
    cater.io.eprint("sh: command not found: {s}\n", .{args[0]});
    cater.posix.exitGroup(127);
}

fn tokenize(line: []const u8, storage: []u8, out: *[max_tokens][:0]const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    var it = mem.tokenizeAny(u8, line, " \t");
    while (it.next()) |tok| {
        if (count >= max_tokens or pos + tok.len + 1 > storage.len) break;
        @memcpy(storage[pos .. pos + tok.len], tok);
        storage[pos + tok.len] = 0;
        out[count] = storage[pos .. pos + tok.len :0];
        pos += tok.len + 1;
        count += 1;
    }
    return count;
}

//! Interactive Cater U-mode Shell (`/bin/sh`).
//!
//! Supports built-ins (`help`, `cd`, `pwd`, `sysinfo`, `clear`, `poweroff`, `exit`),
//! external `/bin/*` program execution (`fork` + `execve` + `wait4`), and
//! single-stage pipelines (`cmd1 | cmd2` via `pipe2` + `dup3`).

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;

const max_tokens: usize = 16;

/// Interactive shell entry point.
pub fn main(_: []const [:0]const u8) u8 {
    var line_buf: [256]u8 = undefined;
    var cwd_buf: [256]u8 = undefined;

    while (true) {
        const cwd_len = cater.posix.getcwd(&cwd_buf);
        const cwd_str: []const u8 = if (cwd_len > 1) cwd_buf[0..@intCast(cwd_len - 1)] else "/";
        cater.io.print("cater:{s}$ ", .{cwd_str});

        const raw_line = cater.io.readLine(&line_buf) orelse return 0;
        const line = mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;

        if (mem.indexOfScalar(u8, line, '|')) |pipe_idx| {
            const left = mem.trim(u8, line[0..pipe_idx], " \t");
            const right = mem.trim(u8, line[pipe_idx + 1 ..], " \t");
            if (left.len == 0 or right.len == 0) {
                cater.io.eprint("sh: invalid pipe syntax\n", .{});
                continue;
            }
            runPipeline(left, right);
            continue;
        }

        var token_buf: [256]u8 = undefined;
        var tokens: [max_tokens][:0]const u8 = undefined;
        const argc = tokenize(line, &token_buf, &tokens);
        if (argc == 0) continue;

        const cmd = tokens[0];
        if (mem.eql(u8, cmd, "exit")) {
            return 0;
        } else if (mem.eql(u8, cmd, "help")) {
            cater.io.writeAll(
                1,
                "Built-ins: help, cd [dir], pwd, sysinfo, clear, poweroff, exit\n" ++
                    "Commands:  ls, cat, echo (supports pipelines: cmd1 | cmd2)\n",
            );
        } else if (mem.eql(u8, cmd, "pwd")) {
            cater.io.print("{s}\n", .{cwd_str});
        } else if (mem.eql(u8, cmd, "cd")) {
            const dest: [:0]const u8 = if (argc > 1) tokens[1] else "/";
            const rc = cater.posix.chdir(dest.ptr);
            if (rc < 0) cater.io.eprint("cd: {s}: error ({d})\n", .{ dest, rc });
        } else if (mem.eql(u8, cmd, "sysinfo")) {
            runSysInfo();
        } else if (mem.eql(u8, cmd, "clear")) {
            cater.io.writeAll(1, "\x1b[2J\x1b[H");
        } else if (mem.eql(u8, cmd, "poweroff")) {
            cater.io.writeAll(1, "Powering off Cater OS...\n");
            cater.native.debugPoweroff(0);
        } else {
            runExternal(tokens[0..argc]);
        }
    }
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
        "Cater Hybrid Kernel v{d}.{d} | CPUs: {d}/{d} online | RAM: {d}/{d} MiB free | Procs: {d} | Uptime: {d} ms\n",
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

fn runExternal(args: []const [:0]const u8) void {
    const pid = cater.posix.fork();
    if (pid < 0) {
        cater.io.eprint("sh: fork failed ({d})\n", .{pid});
        return;
    }
    if (pid == 0) {
        execCommandOrDie(args);
    }

    var wstatus: i32 = 0;
    _ = cater.posix.wait4(@intCast(pid), &wstatus, 0);
    const sig = wstatus & 0x7F;
    if (sig != 0) {
        cater.io.eprint("sh: process {d} terminated by signal {d}\n", .{ pid, sig });
    }
}

fn runPipeline(left_str: []const u8, right_str: []const u8) void {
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
        execCommandOrDie(left_toks[0..left_argc]);
    }

    const right_pid = cater.posix.fork();
    if (right_pid == 0) {
        _ = cater.posix.dup3(fds[0], 0, 0);
        _ = cater.posix.close(fds[0]);
        _ = cater.posix.close(fds[1]);
        execCommandOrDie(right_toks[0..right_argc]);
    }

    _ = cater.posix.close(fds[0]);
    _ = cater.posix.close(fds[1]);

    var st: i32 = 0;
    if (left_pid > 0) _ = cater.posix.wait4(@intCast(left_pid), &st, 0);
    if (right_pid > 0) _ = cater.posix.wait4(@intCast(right_pid), &st, 0);
}

fn execCommandOrDie(args: []const [:0]const u8) noreturn {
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

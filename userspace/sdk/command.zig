//! Userspace command lookup and exec. Borrow arguments and the caller's
//! initial environment, with private scratch space for each invocation.
//! A successful call replaces the process and never returns.

const std = @import("std");
const api = @import("posix.zig");
const p = @import("cater_abi").posix;

/// Bounded command grammar shared by the shell and service definitions.
pub const parser = @import("command_line.zig");
/// Checked unsigned and fixed-point decimal arguments.
pub const number = @import("decimal.zig");
/// Exact durations with unit suffixes.
pub const duration = @import("duration.zig");
/// Linux signal names and numbers.
pub const signal = @import("signal_arg.zig").signal;

/// Null-terminated array of borrowed, null-terminated environment strings.
pub const Environment = [*:null]const ?[*:0]const u8;

/// Look up an exact environment key without modifying the initial stack.
pub fn lookup(env: Environment, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (env[i]) |raw| : (i += 1) {
        const item = std.mem.span(raw);
        if (item.len > key.len and item[key.len] == '=' and std.mem.eql(u8, key, item[0..key.len]))
            return item[key.len + 1 ..];
    }
    return null;
}

/// Resolve a bare command through PATH. Explicit paths bypass the search.
/// Return a negative Linux errno only on failure.
pub fn exec(args: []const [:0]const u8, env: Environment) i64 {
    if (args.len == 0 or args[0].len == 0) return p.negErrno(.ENOENT);
    if (args.len > 32) return p.negErrno(.E2BIG);
    var argv: [32:null]?[*:0]const u8 = @splat(null);
    for (args, 0..) |arg, i| argv[i] = arg.ptr;
    const name = args[0];
    if (std.mem.indexOfScalar(u8, name, '/') != null) return api.execve(name, &argv, env);
    var parts = std.mem.splitScalar(u8, lookup(env, "PATH") orelse "/bin:/usr/bin", ':');
    var failure = p.negErrno(.ENOENT);
    var storage: [512]u8 = undefined;
    while (parts.next()) |dir| {
        const path = if (dir.len == 0) name else std.fmt.bufPrintSentinel(&storage, "{s}/{s}", .{ dir, name }, 0) catch {
            failure = p.negErrno(.ENAMETOOLONG);
            continue;
        };
        const rc = api.execve(path.ptr, &argv, env);
        if (rc == p.negErrno(.EACCES)) failure = rc else if (rc != p.negErrno(.ENOENT) and rc != p.negErrno(.ENOTDIR)) return rc;
    }
    return failure;
}

/// Decode a final wait status using the usual shell signal convention.
pub fn statusCode(status: i32) u8 {
    const sig = status & 127;
    return @intCast(if (sig == 0) (status >> 8) & 255 else 128 + sig);
}

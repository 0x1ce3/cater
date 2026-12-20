//! User command demonstrating local descriptor passing. Only the parent
//! opens the path, after fork. The child reads the received description
//! and validates both the peer identity and the per-message credentials.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.posix;
const local = cater.local;

fn fail(operation: []const u8, rc: i64) u8 {
    cater.io.eprint("fdcat: {s} failed ({d})\n", .{ operation, rc });
    return 1;
}

fn reader(fd: i32, verbose: bool) u8 {
    defer _ = api.close(fd);
    var result = local.Received{};
    var request: [1]u8 = undefined;
    const n = local.receive(fd, &request, &result, abi.MSG_CMSG_CLOEXEC);
    defer result.close();
    if (n == 0) return 1;
    if (n != 1 or request[0] != 'F' or result.count != 1 or result.flags & abi.MSG_CTRUNC != 0)
        return fail("receive", n);
    var peer: abi.Ucred = undefined;
    const rc = local.peerCredentials(fd, &peer);
    if (rc < 0) return fail("peer credentials", rc);
    const sender = result.credentials orelse return fail("missing credentials", -1);
    if (sender.pid != api.getppid() or !std.meta.eql(sender, peer)) return fail("sender identity", -1);
    const file = result.descriptors[0];
    var bytes: [4096]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const size = api.read(file, &bytes);
        if (size < 0) return fail("read", size);
        if (size == 0) break;
        cater.io.writeFully(1, bytes[0..@intCast(size)]) catch return fail("write", -1);
        total += @intCast(size);
    }
    if (verbose) cater.io.eprint("fdcat: sender={d} receiver={d} fd={d} bytes={d}\n", .{ sender.pid, api.getpid(), file, total });
    return 0;
}

/// Print a file through a separate process. Optional diagnostics go to stderr.
pub fn main(args: []const [:0]const u8) u8 {
    const verbose = args.len > 1 and std.mem.eql(u8, args[1], "-v");
    if (args.len != (if (verbose) @as(usize, 3) else 2)) {
        cater.io.eprint("usage: fdcat [-v] path\n", .{});
        return 2;
    }
    const path = args[args.len - 1];
    var fds: [2]i32 = undefined;
    const pair = local.pair(abi.SOCK_SEQPACKET | abi.SOCK_CLOEXEC, &fds);
    if (pair < 0) return fail("socketpair", pair);
    const enabled = local.passCredentials(fds[1], true);
    if (enabled < 0) return fail("SO_PASSCRED", enabled);
    const pid = api.fork();
    if (pid < 0) return fail("fork", pid);
    if (pid == 0) {
        _ = api.close(fds[0]);
        api.exitGroup(reader(fds[1], verbose));
    }
    _ = api.close(fds[1]);
    const opened = api.open(path.ptr, abi.O_RDONLY | abi.O_CLOEXEC, 0);
    var status: u8 = 0;
    if (opened < 0) {
        status = fail(path, opened);
    } else {
        const fd: i32 = @intCast(opened);
        const sent = local.send(fds[0], "F", &.{fd}, abi.MSG_NOSIGNAL);
        _ = api.close(fd);
        if (sent != 1) status = fail("send", sent);
    }
    _ = api.close(fds[0]);
    var code: i32 = -1;
    if (api.wait4(@intCast(pid), &code, 0) != pid or code != 0) return 1;
    return status;
}

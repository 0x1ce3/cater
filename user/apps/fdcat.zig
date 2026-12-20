//! Userspace file handoff over sequenced packets. The receiver validates
//! the sending process against the connected peer. Only the sender opens
//! the input path, after fork or after connecting to a named listener.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.posix;
const local = cater.local;

fn fail(operation: []const u8, rc: i64) u8 {
    cater.io.eprint("fdcat: {s} failed ({d})\n", .{ operation, rc });
    return 1;
}

fn reader(fd: i32, verbose: bool, parent: ?i64) u8 {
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
    if ((parent != null and sender.pid != parent.?) or !std.meta.eql(sender, peer)) return fail("sender identity", -1);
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

fn sendFile(fd: i32, path: [:0]const u8) u8 {
    const opened = api.open(path.ptr, abi.O_RDONLY | abi.O_CLOEXEC, 0);
    if (opened < 0) return fail(path, opened);
    const file: i32 = @intCast(opened);
    defer _ = api.close(file);
    const sent = local.send(fd, "F", &.{file}, abi.MSG_NOSIGNAL);
    return if (sent == 1) 0 else fail("send", sent);
}

fn paired(path: [:0]const u8, verbose: bool) u8 {
    var fds: [2]i32 = undefined;
    const pair = local.pair(abi.SOCK_SEQPACKET | abi.SOCK_CLOEXEC, &fds);
    if (pair < 0) return fail("socketpair", pair);
    const enabled = local.passCredentials(fds[1], true);
    if (enabled < 0) return fail("SO_PASSCRED", enabled);
    const pid = api.fork();
    if (pid < 0) return fail("fork", pid);
    if (pid == 0) {
        _ = api.close(fds[0]);
        api.exitGroup(reader(fds[1], verbose, api.getppid()));
    }
    _ = api.close(fds[1]);
    const status = sendFile(fds[0], path);
    _ = api.close(fds[0]);
    var code: i32 = -1;
    if (api.wait4(@intCast(pid), &code, 0) != pid or code != 0) return 1;
    return status;
}

fn releasePath(name: [:0]const u8, inode: u64) void {
    var current: abi.Stat = .{};
    if (api.stat(name.ptr, &current) == 0 and current.st_ino == inode and current.st_mode & abi.S_IFMT == abi.S_IFSOCK)
        _ = api.unlink(name.ptr, 0);
}

fn listen(fd: i32, address: *const local.Address, name: [:0]const u8, verbose: bool) u8 {
    const bound = local.bind(fd, address);
    if (bound < 0) return fail("bind", bound);
    const pathname = address.pathName() != null;
    var st: abi.Stat = .{};
    if (pathname) {
        const rc = api.stat(name.ptr, &st);
        if (rc < 0) return fail("stat", rc);
    }
    defer if (pathname) releasePath(name, st.st_ino);
    if (local.passCredentials(fd, true) < 0 or api.setReceiveTimeout(fd, 3_000_000) < 0)
        return fail("socket options", -1);
    const listening = api.listen(fd, 1);
    if (listening < 0) return fail("listen", listening);
    const accepted = local.accept(fd, null, abi.SOCK_CLOEXEC);
    if (accepted < 0) return fail("accept", accepted);
    return reader(@intCast(accepted), verbose, null);
}

fn named(name: [:0]const u8, path: ?[:0]const u8, verbose: bool) u8 {
    const address = (if (name.len > 0 and name[0] == '@') local.Address.abstract(name[1..]) else local.Address.pathname(name)) catch
        return usage();
    const opened = local.socket(abi.SOCK_SEQPACKET | abi.SOCK_CLOEXEC | if (path != null) abi.SOCK_NONBLOCK else @as(u32, 0));
    if (opened < 0) return fail("socket", opened);
    const fd: i32 = @intCast(opened);
    defer _ = api.close(fd);
    const file = path orelse return listen(fd, &address, name, verbose);
    // The shell can start either side of a pipeline first.
    var rc: i64 = 0;
    for (0..300) |_| {
        rc = local.connect(fd, &address);
        if (rc == 0) break;
        if (rc != abi.negErrno(.ENOENT) and rc != abi.negErrno(.ECONNREFUSED) and rc != abi.negErrno(.EAGAIN))
            return fail("connect", rc);
        _ = api.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    if (rc != 0) return fail("connect", rc);
    if (verbose) {
        var peer: abi.Ucred = undefined;
        const status = local.peerCredentials(fd, &peer);
        if (status < 0) return fail("peer credentials", status);
        cater.io.eprint("fdcat: connected={s} peer={d}\n", .{ name, peer.pid });
    }
    return sendFile(fd, file);
}

fn usage() u8 {
    cater.io.eprint("usage: fdcat [-v] path | --send name path | --listen name\n", .{});
    return 2;
}

/// Print a file through a child, or exchange it between independent programs.
pub fn main(args: []const [:0]const u8) u8 {
    const verbose = args.len > 1 and std.mem.eql(u8, args[1], "-v");
    const params = args[@min(args.len, if (verbose) @as(usize, 2) else 1)..];
    if (params.len == 0) return usage();
    if (std.mem.eql(u8, params[0], "--send"))
        return if (params.len == 3) named(params[1], params[2], verbose) else usage();
    if (std.mem.eql(u8, params[0], "--listen"))
        return if (params.len == 2) named(params[1], null, verbose) else usage();
    return if (params.len == 1) paired(params[0], verbose) else usage();
}

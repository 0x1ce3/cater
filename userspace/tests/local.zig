//! User integration suites for local sockets. Every probe runs in its own
//! process. The SDK cases close all installed files before reusing a result.

const harness = @import("command.zig");
const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const local = cater.local;
const support = @import("support.zig");
const greeting = support.greeting;
const assert = support.assert;
const passed = support.passed;

fn both(option: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        harness.captureTool(&.{ path, option }, null, 0, expected, true);
}

/// Check the same interfaces with both C runtimes and the freestanding SDK.
pub fn run() void {
    both("--local", "musl local sockets passed\n");
    cater.io.writeAll(1, passed(48) ++ "Local socket pairs, streams, records, shutdown and backpressure\n");
    both("--rights", "musl local rights passed\n");
    cater.io.writeAll(1, passed(49) ++ "Local rights, credentials, peek, truncation, fd limits and rollback\n");
    both("--local-life", "musl local lifetime passed\n");
    cater.io.writeAll(1, passed(50) ++ "Local lifetime, concurrent transfer, exec, close chains and SIGPIPE\n");
    sdk();
    harness.captureTool(&.{ "/bin/fdcat", "/etc/motd" }, null, 0, greeting, true);
    harness.tool(&.{ "/bin/fdcat", "-v", "/etc/motd" }, 0, std.fmt.comptimePrint("bytes={d}", .{greeting.len}));
    harness.tool(&.{ "/bin/fdcat", "/tmp/no-such-fdcat-file" }, 1, "failed (-2)");
    harness.tool(&.{"/bin/fdcat"}, 2, "usage: fdcat");
    cater.io.writeAll(1, passed(51) ++ "Local SDK, received files, batches, sendfile and fdcat\n");
    both("--unix", "musl unix names passed\n");
    cater.io.writeAll(1, passed(52) ++ "Local names, inode reuse, address lengths and accept rollback\n");
    both("--unix-dgram", "musl unix datagrams passed\n");
    cater.io.writeAll(1, passed(53) ++ "Local datagrams, filtering, source names, disconnect and batches\n");
    both("--unix-life", "musl unix lifetime passed\n");
    cater.io.writeAll(1, passed(54) ++ "Named socket lifetime, exec, queued rights and concurrent connects\n");
    namedSdk();
    namedCommands();
    cater.io.writeAll(1, passed(55) ++ "Named socket SDK, independent fdcat processes and path cleanup\n");
    inventory();
    releasePath();
    cater.io.writeAll(1, passed(56) ++ "Local socket inventory, netstat -x, escaped names and inode-safe cleanup\n");
}

fn sdk() void {
    var pair: [2]i32 = undefined;
    assert(local.pair(p.SOCK_SEQPACKET | p.SOCK_CLOEXEC, &pair) == 0, "suite51: socketpair");
    assert(local.passCredentials(pair[1], true) == 0, "suite51: credentials");
    const file: i32 = @intCast(api.open("/etc/motd", p.O_RDONLY, 0));
    assert(file >= 0, "suite51: open");
    var peer: p.Ucred = undefined;
    assert(local.peerCredentials(pair[0], &peer) == 0 and peer.pid == api.getpid(), "suite51: peer");
    assert(local.send(pair[0], "two", &.{ file, file }, 0) == 3, "suite51: send rights");
    var result = local.Received{};
    var bytes: [64]u8 = undefined;
    assert(local.receive(pair[1], &bytes, &result, p.MSG_CMSG_CLOEXEC) == 3 and result.count == 2, "suite51: receive rights");
    assert(std.meta.eql(peer, result.credentials.?) and result.flags & p.MSG_CTRUNC == 0, "suite51: sender");
    const first = result.descriptors[0];
    const second = result.descriptors[1];
    assert(first != second and api.fcntl(first, p.F_GETFD, 0) == p.FD_CLOEXEC, "suite51: separate slots");
    assert(api.read(first, bytes[0..2]) == 2 and api.read(second, bytes[2..7]) == 5, "suite51: shared offset");
    assert(std.mem.eql(u8, bytes[0..7], "Welcome"), "suite51: received data");
    result.close();
    const remaining = greeting[7..];
    assert(api.sendfile(pair[0], file, null, 4096) == remaining.len, "suite51: sendfile");
    assert(local.receive(pair[1], &bytes, &result, 0) == remaining.len and result.count == 0, "suite51: read file");
    assert(std.mem.eql(u8, bytes[0..remaining.len], remaining) and result.credentials.?.pid == peer.pid, "suite51: file data");

    // A bad control buffer in entry two must leave its file available for retry.
    for (0..2) |_| assert(local.send(pair[0], "x", &.{file}, 0) == 1, "suite51: batch send");
    var storage: [64]u8 = undefined;
    const vector = [_]p.IoVec{p.IoVec.output(&bytes)};
    var messages: [2]p.MMsgHdr = @splat(.{ .msg_hdr = p.MsgHdr.init(&vector) });
    messages[0].msg_hdr.msg_control = @intFromPtr(&storage);
    messages[0].msg_hdr.msg_controllen = storage.len;
    messages[1].msg_hdr.msg_control = 1;
    messages[1].msg_hdr.msg_controllen = storage.len;
    assert(api.recvmmsg(pair[1], &messages, 0, null) == 1 and messages[0].msg_len == 1, "suite51: completed prefix");
    var reader = p.cmsg.Reader{ .remaining = storage[0..messages[0].msg_hdr.msg_controllen] };
    const cred = (reader.next() catch unreachable).?;
    assert(cred.kind == p.SCM_CREDENTIALS, "suite51: batch sender");
    const rights = (reader.next() catch unreachable).?;
    const received = rights.value(i32) catch unreachable;
    assert(rights.kind == p.SCM_RIGHTS and api.close(received) == 0, "suite51: batch file");
    assert(local.receive(pair[1], &bytes, &result, p.MSG_DONTWAIT) == 1 and result.count == 1, "suite51: retry");
    result.close();
    assert(api.close(file) == 0 and api.close(pair[0]) == 0 and api.close(pair[1]) == 0, "suite51: cleanup");
}

fn namedSdk() void {
    const service = local.Address.abstract("ut\x00service\x00") catch unreachable;
    const client = local.Address.abstract("ut\x00client") catch unreachable;
    const listener: i32 = @intCast(local.socket(p.SOCK_STREAM | p.SOCK_CLOEXEC));
    const stream: i32 = @intCast(local.socket(p.SOCK_STREAM | p.SOCK_CLOEXEC));
    assert(listener >= 0 and stream >= 0, "suite55: open");
    assert(local.bind(listener, &service) == 0 and api.listen(listener, 2) == 0, "suite55: listen");
    assert(local.bind(stream, &client) == 0 and local.connect(stream, &service) == 0, "suite55: connect");
    var name: local.Address = .{};
    const child: i32 = @intCast(local.accept(listener, &name, p.SOCK_NONBLOCK | p.SOCK_CLOEXEC));
    assert(child >= 0 and std.mem.eql(u8, name.bytes(), client.bytes()), "suite55: peer name");
    assert(local.address(child, false, &name) == 0 and std.mem.eql(u8, name.bytes(), service.bytes()), "suite55: local name");
    assert(local.address(stream, true, &name) == 0 and std.mem.eql(u8, name.bytes(), service.bytes()), "suite55: remote name");
    assert(api.close(listener) == 0 and api.close(stream) == 0 and api.close(child) == 0, "suite55: close streams");

    const server: i32 = @intCast(local.socket(p.SOCK_DGRAM | p.SOCK_NONBLOCK));
    const sender: i32 = @intCast(local.socket(p.SOCK_DGRAM | p.SOCK_NONBLOCK));
    assert(local.bind(server, &service) == 0 and local.bind(sender, &client) == 0, "suite55: bind datagrams");
    assert(local.passCredentials(server, true) == 0, "suite55: sender data");
    const file: i32 = @intCast(api.open("/etc/motd", p.O_RDONLY, 0));
    assert(file >= 0 and local.sendTo(sender, "!", &.{file}, 0, &service) == 1, "suite55: addressed rights");
    assert(api.close(file) == 0 and api.close(sender) == 0, "suite55: sender exit");
    var buf: [greeting.len]u8 = undefined;
    var received = local.Received{};
    assert(local.receive(server, &buf, &received, p.MSG_CMSG_CLOEXEC) == 1 and buf[0] == '!', "suite55: payload");
    assert(received.source != null and std.mem.eql(u8, received.source.?.bytes(), client.bytes()), "suite55: source");
    assert(received.count == 1 and received.credentials.?.pid == api.getpid(), "suite55: credentials");
    assert(api.read(received.descriptors[0], &buf) == buf.len and std.mem.eql(u8, &buf, greeting), "suite55: contents");
    received.close();
    assert(api.close(server) == 0, "suite55: close datagrams");
}

fn namedCommands() void {
    const capture = harness.captureTool;
    const command = "/bin/fdcat --send @demo /etc/motd | /bin/fdcat --listen @demo";
    capture(&.{ "/bin/busybox", "sh", "-c", command }, null, 0, greeting, true);
    const pipeline = "/bin/fdcat --send /tmp/handoff /bin/fdcat | /bin/fdcat --listen /tmp/handoff > /tmp/received";
    capture(&.{ "/usr/bin/busybox", "sh", "-c", pipeline }, null, 0, "", true);
    var stat: p.Stat = .{};
    assert(api.stat("/tmp/handoff", &stat) == p.negErrno(.ENOENT), "suite55: unlink socket");
    harness.tool(&.{ "/bin/fdcat", "--listen", "/tmp/received" }, 1, "bind failed (-98)");
    harness.tool(&.{ "/bin/cmp", "/bin/fdcat", "/tmp/received" }, 0, "");
    assert(api.unlink("/tmp/received", 0) == 0, "suite55: unlink data");
    harness.tool(&.{ "/bin/fdcat", "--send" }, 2, "usage: fdcat");
}

fn inventory() void {
    const native = cater.abi.native;
    var rows: [native.local_page_size + 1]native.LocalSocketInfo = undefined;
    const list = cater.native.localSockets;
    assert(list(&rows, 0) == 0, "suite56: leaked local socket");
    const address = local.Address.abstract("ut\x00inventory") catch unreachable;
    const fd: i32 = @intCast(local.socket(p.SOCK_SEQPACKET));
    const c: i32 = @intCast(local.socket(p.SOCK_SEQPACKET));
    assert(local.bind(fd, &address) == 0 and api.listen(fd, 2) == 0 and local.connect(c, &address) == 0, "suite56: setup");
    assert(local.send(c, "msg", &.{1}, 0) == 3, "suite56: queued rights");
    assert(api.syscall3(native.Sys.local_sockets, 1, 1, 0) == p.negErrno(.EFAULT), "suite56: copy fault");
    assert(list(&.{}, 0) == 0 and list(&rows, 0) == 3, "suite56: list");
    assert(rows[0].state == .listen and rows[0].queued == 1 and rows[0].capacity == 2, "suite56: backlog");
    assert(rows[1].state == .connected and rows[1].peer_id == rows[2].id, "suite56: client");
    assert(rows[2].state == .pending and rows[2].peer_id == rows[1].id, "suite56: pending");
    assert(rows[2].bytes == 3 and rows[2].files == 1 and rows[2].peer_pid == api.getpid(), "suite56: rights");
    harness.tool(&.{ "/bin/netstat", "-x" }, 0, "@ut\\x00inventory");
    const accepted: i32 = @intCast(local.accept(fd, null, 0));
    assert(accepted >= 0 and api.close(fd) == 0 and api.close(c) == 0, "suite56: close peer");
    const cursor = rows[1].id;
    assert(list(&rows, cursor) == 1 and rows[0].state == .disconnected, "suite56: disconnected");
    assert(api.close(accepted) == 0 and list(&rows, 0) == 0, "suite56: retire");
    var fds: [native.local_page_size + 1]i32 = undefined;
    for (&fds) |*slot| {
        slot.* = @intCast(local.socket(p.SOCK_DGRAM));
        assert(slot.* >= 0, "suite56: opened");
    }
    assert(list(&rows, 0) == native.local_page_size, "suite56: page bound");
    for (1..native.local_page_size) |i| assert(rows[i - 1].id < rows[i].id, "suite56: order");
    const last = rows[native.local_page_size - 1].id;
    assert(api.close(fds[native.local_page_size - 1]) == 0, "suite56: invalidate cursor");
    assert(list(&rows, last) == 1 and rows[0].id > last, "suite56: next page");
    for (fds, 0..) |n, i| {
        if (i != native.local_page_size - 1) assert(api.close(n) == 0, "suite56: close");
    }
    harness.tool(&.{ "/bin/netstat", "-x" }, 0, "No local sockets");
}

fn releasePath() void {
    const path = "/tmp/live-socket";
    const name = local.Address.pathname(path) catch unreachable;
    const fd: i32 = @intCast(local.socket(p.SOCK_STREAM));
    assert(fd >= 0 and local.bind(fd, &name) == 0, "suite56: first binding");
    harness.tool(&.{ "/bin/ls", "/tmp" }, 0, "s live-socket");
    assert(api.unlink(path, 0) == 0, "suite56: unlink");
    const second: i32 = @intCast(local.socket(p.SOCK_STREAM));
    assert(local.bind(second, &name) == 0, "suite56: bind replacement");
    const remove = cater.native.localUnlink;
    assert(remove(fd) == p.negErrno(.ENOENT) and remove(second) == 0, "suite56: stale socket");
    const file: i32 = @intCast(api.open(path, p.O_CREAT | p.O_EXCL | p.O_WRONLY, 0o600));
    assert(file >= 0 and api.close(file) == 0, "suite56: create ordinary file");
    assert(remove(second) == p.negErrno(.ENOENT) and api.unlink(path, 0) == 0, "suite56: preserve file");
    assert(api.close(second) == 0 and api.close(fd) == 0, "suite56: close stale sockets");
    assert(remove(-1) == p.negErrno(.EBADF) and remove(1) == p.negErrno(.ENOTSOCK), "suite56: wrong file");
}

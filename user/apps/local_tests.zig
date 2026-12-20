//! User integration suites for local sockets. Every probe runs in its own
//! process. The SDK cases close all installed files before reusing a result.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const local = cater.local;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;

fn both(option: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, option }, null, 0, expected, true);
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
    support.captureTool(&.{ "/bin/fdcat", "/etc/motd" }, null, 0, "Welcome to Cater Kernel\n", true);
    support.tool(&.{ "/bin/fdcat", "-v", "/etc/motd" }, 0, "bytes=24");
    support.tool(&.{ "/bin/fdcat", "/tmp/no-such-fdcat-file" }, 1, "failed (-2)");
    support.tool(&.{"/bin/fdcat"}, 2, "usage: fdcat");
    cater.io.writeAll(1, passed(51) ++ "Local SDK, received files, batches, sendfile and fdcat\n");
    both("--unix", "musl unix names passed\n");
    cater.io.writeAll(1, passed(52) ++ "Local names, inode reuse, address lengths and accept rollback\n");
    both("--unix-dgram", "musl unix datagrams passed\n");
    cater.io.writeAll(1, passed(53) ++ "Local datagrams, filtering, source names, disconnect and batches\n");
    both("--unix-life", "musl unix lifetime passed\n");
    cater.io.writeAll(1, passed(54) ++ "Named socket lifetime, exec, queued rights and concurrent connects\n");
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
    assert(api.sendfile(pair[0], file, null, 4096) == 17, "suite51: sendfile");
    assert(local.receive(pair[1], &bytes, &result, 0) == 17 and result.count == 0, "suite51: read file");
    assert(std.mem.eql(u8, bytes[0..17], " to Cater Kernel\n") and result.credentials.?.pid == peer.pid, "suite51: file data");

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

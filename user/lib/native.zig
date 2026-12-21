//! Standalone U-mode Cater Native Capability syscall wrappers (`0xCA7E_0000+`).
//!
//! Uses the shared ABI, POSIX socket wrappers and DNS codec. Provides
//! ergonomic userspace access to `SysInfo`, `VmObject`, `Channel` IPC with
//! capability transfer, `FileObject -> VmObject` export, and zero-copy `spawn`.

const abi = @import("cater_abi");
const posix_wrap = @import("posix.zig");

pub const native = abi.native;

/// Fill as many process records as fit. A successful result is the count.
pub fn processes(records: []native.ProcessInfo) i64 {
    return posix_wrap.syscall2(native.Sys.processes, @intFromPtr(records.ptr), records.len);
}

/// List live tasks in one process. PID zero selects the calling process.
pub fn threads(pid: u32, rows: []native.ThreadInfo) i64 {
    return posix_wrap.syscall3(native.Sys.threads, pid, @intFromPtr(rows.ptr), rows.len);
}

/// Sample one process's mapping and resident byte counts. Zero selects self.
pub fn processMemory(pid: u32, result: *native.ProcessMemory) i64 {
    return posix_wrap.syscall2(native.Sys.process_memory, pid, @intFromPtr(result));
}

/// Snapshot readiness scans, actual sleeps and their wake causes for this thread.
pub fn ioStats(stats: *native.IoStats) i64 {
    return posix_wrap.syscall1(native.Sys.io_stats, @intFromPtr(stats));
}

/// Return the number of CPU rows written. An empty slice requests just
/// the totals. A short slice leaves the aggregate and online count intact.
pub fn systemStats(info: *native.monitor.System, rows: []native.monitor.Cpu) i64 {
    return posix_wrap.syscall3(native.Sys.system_stats, @intFromPtr(info), @intFromPtr(rows.ptr), rows.len);
}

/// Queries live kernel telemetry (`SysInfo`).
pub fn sysInfo(info: *native.SysInfo) i64 {
    return posix_wrap.syscall1(native.Sys.sys_info, @intFromPtr(info));
}

/// Allocates a zero-filled anonymous `VmObject` of `size_bytes`, returning a capability handle.
pub fn vmoCreate(size_bytes: usize) i64 {
    return posix_wrap.syscall1(native.Sys.vmo_create, size_bytes);
}

/// Maps VMO `handle` into the calling process's address space with `prot`, returning the mapped VA.
pub fn vmoMap(handle: u32, length: usize, prot: u32) i64 {
    return posix_wrap.syscall3(native.Sys.vmo_map, handle, length, prot);
}

/// Reads bytes from VMO `handle` at `offset` into `dst`.
pub fn vmoRead(handle: u32, offset: u64, dst: []u8) i64 {
    return posix_wrap.syscall4(native.Sys.vmo_read, handle, offset, @intFromPtr(dst.ptr), dst.len);
}

/// Writes `src` bytes into VMO `handle` at `offset`.
pub fn vmoWrite(handle: u32, offset: u64, src: []const u8) i64 {
    return posix_wrap.syscall4(native.Sys.vmo_write, handle, offset, @intFromPtr(src.ptr), src.len);
}

/// Creates a connected pair of bidirectional `Channel` endpoint handles into `out_pair`.
pub fn channelCreate(out_pair: *[2]u32) i64 {
    return posix_wrap.syscall1(native.Sys.channel_create, @intFromPtr(out_pair));
}

/// Sends inline `bytes` and transfers `handles` across `chan_handle`.
pub fn channelSend(chan_handle: u32, bytes: []const u8, handles: []const u32) i64 {
    const msg = native.ChannelSendMsg{
        .bytes_ptr = if (bytes.len > 0) @intFromPtr(bytes.ptr) else 0,
        .bytes_len = bytes.len,
        .handles_ptr = if (handles.len > 0) @intFromPtr(handles.ptr) else 0,
        .handles_len = handles.len,
    };
    return posix_wrap.syscall2(native.Sys.channel_send, chan_handle, @intFromPtr(&msg));
}

/// Receives a message from `chan_handle`, returning `{ bytes_read, handles_read }` or a negative errno.
pub fn channelRecv(
    chan_handle: u32,
    byte_buf: []u8,
    handle_buf: []u32,
    flags: u64,
    out_bytes: *usize,
    out_handles: *usize,
) i64 {
    var msg = native.ChannelRecvMsg{
        .bytes_ptr = if (byte_buf.len > 0) @intFromPtr(byte_buf.ptr) else 0,
        .bytes_cap = byte_buf.len,
        .handles_ptr = if (handle_buf.len > 0) @intFromPtr(handle_buf.ptr) else 0,
        .handles_cap = handle_buf.len,
    };
    const rc = posix_wrap.syscall3(native.Sys.channel_recv, chan_handle, @intFromPtr(&msg), flags);
    if (rc >= 0) {
        out_bytes.* = @intCast(msg.actual_bytes);
        out_handles.* = @intCast(msg.actual_handles);
    }
    return rc;
}

/// Closes capability `handle` in the calling process's `HandleTable`.
pub fn handleClose(handle: u32) i64 {
    return posix_wrap.syscall1(native.Sys.handle_close, handle);
}

/// Duplicates `handle` with monotonically attenuated `rights_mask`.
pub fn handleDup(handle: u32, rights_mask: u32) i64 {
    return posix_wrap.syscall2(native.Sys.handle_dup, handle, rights_mask);
}

/// Exports open POSIX file descriptor `fd` as a read-only mappable `VmObject` capability handle.
pub fn fileAsVmo(fd: i32) i64 {
    return posix_wrap.syscall1(native.Sys.file_as_vmo, @bitCast(@as(i64, fd)));
}

/// Native zero-copy spawn creating a new child process directly from ELF binary `path`.
pub fn processSpawn(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) i64 {
    return posix_wrap.syscall3(native.Sys.process_spawn, @intFromPtr(path), @intFromPtr(argv), @intFromPtr(envp));
}

/// Returns one for a copied PCI function, zero at the end or negative errno.
pub fn pciInfo(index: u64, info: *native.PciInfo) i64 {
    return posix_wrap.syscall2(native.Sys.pci_info, index, @intFromPtr(info));
}

/// Reads network configuration and counters for the primary interface.
pub fn netInfo(info: *native.NetInfo) i64 {
    return posix_wrap.syscall1(native.Sys.net_info, @intFromPtr(info));
}

/// Sends one ICMP probe to a numeric IPv4 address, first octet in bits 31..24.
/// Returns microseconds on success or a negative errno.
pub fn ping(address: u32) i64 {
    return posix_wrap.syscall1(native.Sys.net_ping, address);
}

/// Requests controlled QEMU/platform poweroff with exit status `exit_code`.
pub fn debugPoweroff(exit_code: u32) noreturn {
    _ = posix_wrap.syscall1(native.Sys.debug_poweroff, exit_code);
    posix_wrap.exitGroup(@truncate(exit_code));
}

/// Reads the interface snapshot, DNS server and remaining DHCP lease together.
pub fn netConfig(config: *native.NetConfig) i64 {
    return posix_wrap.syscall1(native.Sys.net_config, @intFromPtr(config));
}

/// Read loopback counters, including on systems without Ethernet.
pub fn loopbackInfo(info: *native.LoopbackInfo) i64 {
    return posix_wrap.syscall1(native.Sys.loopback_info, @intFromPtr(info));
}

/// List UDP group subscriptions and bind settings.
pub fn udpGroups(records: []native.GroupInfo) i64 {
    return posix_wrap.syscall2(native.Sys.udp_groups, @intFromPtr(records.ptr), records.len);
}

/// Read cumulative IPv4 broadcast, multicast and IGMP statistics.
pub fn groupStats(stats: *native.GroupStats) i64 {
    return posix_wrap.syscall1(native.Sys.group_stats, @intFromPtr(stats));
}

/// List up to local_page_size endpoints after a socket ID. Start with zero.
pub fn localSockets(records: []native.LocalSocketInfo, after: u64) i64 {
    return posix_wrap.syscall3(native.Sys.local_sockets, @intFromPtr(records.ptr), records.len, after);
}

/// Remove the bound pathname if it still refers to this local socket.
pub fn localUnlink(fd: i32) i64 {
    return posix_wrap.syscall1(native.Sys.local_unlink, @bitCast(@as(i64, fd)));
}

/// Lists TCP connections and bound UDP sockets in one kernel snapshot.
pub fn netEndpoints(records: []native.EndpointInfo) i64 {
    return posix_wrap.syscall2(native.Sys.net_endpoints, @intFromPtr(records.ptr), records.len);
}

/// Return one coherent set of TCP transport statistics, up to records.len.
pub fn tcpStats(records: []native.TcpStats) i64 {
    return posix_wrap.syscall2(native.Sys.tcp_stats, @intFromPtr(records.ptr), records.len);
}

/// Sends one UDP request and copies a matching reply, returning its byte count.
pub fn udpExchange(address: u32, port: u16, request: []const u8, response: []u8) i64 {
    return posix_wrap.syscall6(native.Sys.udp_exchange, address, port, @intFromPtr(request.ptr), request.len, @intFromPtr(response.ptr), response.len);
}

/// Resolve localhost without a lease and use DHCP's DNS server for other names.
pub fn resolve(host: []const u8) !u32 {
    const ascii = @import("std").ascii;
    if (ascii.eqlIgnoreCase(host, "localhost") or ascii.eqlIgnoreCase(host, "localhost.")) return native.loopback_address;
    var config: native.NetConfig = .{};
    if (netConfig(&config) < 0) return error.NoDevice;
    if (config.dns == 0) return error.NoDnsServer;
    return lookup(host, config.dns, 53);
}

/// A connected UDP socket filters senders. Retry a matching truncated reply over TCP.
pub fn lookup(host: []const u8, server: u32, port: u16) !u32 {
    const dns = @import("dns.zig");
    var clock: abi.posix.Timespec = .{};
    if (posix_wrap.clockGettime(abi.posix.CLOCK_MONOTONIC, &clock) < 0) return error.ClockUnavailable;
    const id: u16 = @truncate(@as(u64, @bitCast(clock.tv_nsec ^ clock.tv_sec)));
    var request: [512]u8 = undefined;
    var reply: [native.udp_max_payload]u8 = undefined;
    const packet = try dns.query(host, id, &request);
    const p = abi.posix;
    const rc = posix_wrap.socket(p.AF_INET, p.SOCK_DGRAM | p.SOCK_CLOEXEC, p.IPPROTO_UDP);
    if (rc < 0) return error.NetworkUnavailable;
    const fd: i32 = @intCast(rc);
    defer _ = posix_wrap.close(fd);
    const peer = p.SockAddrIn.init(server, port);
    if (posix_wrap.connect(fd, &peer) < 0) return error.NetworkUnavailable;
    const sent = posix_wrap.write(fd, packet);
    if (sent == p.negErrno(.ETIMEDOUT)) return error.TimedOut;
    if (sent == p.negErrno(.EBUSY)) return error.Busy;
    if (sent != packet.len) return error.NetworkUnavailable;
    for (0..4) |_| {
        const n = posix_wrap.read(fd, &reply);
        if (n == p.negErrno(.EAGAIN)) return error.TimedOut;
        if (n < 0) return error.NetworkUnavailable;
        if (n < 2 or reply[0] != packet[0] or reply[1] != packet[1]) continue;
        return dns.answer(packet, reply[0..@intCast(n)]) catch |err| switch (err) {
            error.Truncated => lookupTcp(&peer, packet),
            else => err,
        };
    }
    return error.TimedOut;
}

fn readExact(fd: i32, buffer: []u8) !void {
    var used: usize = 0;
    while (used < buffer.len) {
        const n = posix_wrap.read(fd, buffer[used..]);
        if (n == abi.posix.negErrno(.EAGAIN)) return error.TimedOut;
        if (n < 0) return error.NetworkUnavailable;
        if (n == 0) return error.Malformed;
        used += @intCast(n);
    }
}

// DNS over TCP uses a two-byte network-order length. Bound stack use and
// consume exactly one response even when the prefix crosses segment boundaries.
noinline fn lookupTcp(peer: *const abi.posix.SockAddrIn, query: []const u8) !u32 {
    const mem = @import("std").mem;
    const p = abi.posix;
    const rc = posix_wrap.socket(p.AF_INET, p.SOCK_STREAM | p.SOCK_CLOEXEC, 0);
    if (rc < 0) return error.NetworkUnavailable;
    const fd: i32 = @intCast(rc);
    defer _ = posix_wrap.close(fd);
    if (posix_wrap.connect(fd, peer) != 0) return error.NetworkUnavailable;
    if (posix_wrap.setReceiveTimeout(fd, 2_000_000) < 0) return error.NetworkUnavailable;
    var request: [514]u8 = undefined;
    mem.writeInt(u16, request[0..2], @intCast(query.len), .big);
    @memcpy(request[2..][0..query.len], query);
    var sent: usize = 0;
    while (sent < query.len + 2) {
        const n = posix_wrap.write(fd, request[sent .. query.len + 2]);
        if (n <= 0) return error.NetworkUnavailable;
        sent += @intCast(n);
    }
    var prefix: [2]u8 = undefined;
    try readExact(fd, &prefix);
    const len = mem.readInt(u16, &prefix, .big);
    var response: [4096]u8 = undefined;
    if (len < 12) return error.Malformed;
    if (len > response.len) return error.ResponseTooLarge;
    try readExact(fd, response[0..len]);
    return @import("dns.zig").answer(query, response[0..len]);
}

/// Connects to a remote IPv4 TCP endpoint. Release the handle with handleClose.
pub fn tcpConnect(address: u32, port: u16) i64 {
    return posix_wrap.syscall2(native.Sys.tcp_connect, address, port);
}

/// Open a native TCP stream with a network-order IPv6 address and zone.
pub fn tcpConnect6(address: abi.ipv6.Address, port: u16, scope: u32) i64 {
    return posix_wrap.syscall3(native.Sys.tcp_connect6, @intFromPtr(&address), port, scope);
}

/// Snapshot IPv6 TCP streams and listener queues.
pub fn tcp6Info(records: []native.Tcp6Info) i64 {
    return posix_wrap.syscall2(native.Sys.tcp6_info, @intFromPtr(records.ptr), records.len);
}

/// Returns the acknowledged prefix length or a negative errno.
pub fn tcpWrite(handle: u32, bytes: []const u8) i64 {
    return posix_wrap.syscall3(native.Sys.tcp_write, handle, @intFromPtr(bytes.ptr), bytes.len);
}

/// Sends the whole buffer, handling peer MSS and window limits.
pub fn tcpWriteAll(handle: u32, bytes: []const u8) i64 {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = tcpWrite(handle, bytes[sent..]);
        if (n <= 0) return if (n == 0) abi.posix.negErrno(.EPIPE) else n;
        sent += @intCast(n);
    }
    return @intCast(sent);
}

/// Receives up to buffer.len bytes. Zero on a nonempty request means EOF.
pub fn tcpRead(handle: u32, buffer: []u8) i64 {
    return posix_wrap.syscall3(native.Sys.tcp_read, handle, @intFromPtr(buffer.ptr), buffer.len);
}

/// Ends writes while allowing the peer's remaining bytes to be read.
pub fn tcpShutdown(handle: u32) i64 {
    return posix_wrap.syscall1(native.Sys.tcp_shutdown, handle);
}

/// Snapshot the serial console and allocated pseudoterminals without opening them.
pub fn terminals(rows: []native.TerminalInfo) i64 {
    return posix_wrap.syscall2(native.Sys.terminals, @intFromPtr(rows.ptr), rows.len);
}

/// Snapshot IPv6 addresses, lifetimes, router and protocol counters.
pub fn ipv6Info(info: *native.Ipv6Info) i64 {
    return posix_wrap.syscall1(native.Sys.ipv6_info, @intFromPtr(info));
}

/// Copy the IPv6 neighbor cache into a bounded array.
pub fn neighbors6(records: []native.Neighbor6) i64 {
    return posix_wrap.syscall2(native.Sys.neighbors6, @intFromPtr(records.ptr), records.len);
}

/// Copy active IPv6 UDP bindings and subscriptions.
pub fn udp6Info(records: []native.Udp6Info) i64 {
    return posix_wrap.syscall2(native.Sys.udp6_info, @intFromPtr(records.ptr), records.len);
}

/// Return ICMPv6 round-trip microseconds after neighbor discovery.
pub fn ping6(address: abi.ipv6.Address, scope: u32) i64 {
    return posix_wrap.syscall2(native.Sys.ping6, @intFromPtr(&address), scope);
}

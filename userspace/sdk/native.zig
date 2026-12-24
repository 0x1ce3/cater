//! Standalone U-mode Cater Native Capability syscall wrappers (`0xCA7E_0000+`).
//!
//! Uses the shared ABI, POSIX socket wrappers and DNS codec. Provides
//! ergonomic userspace access to `SysInfo`, `VmObject`, `Channel` IPC with
//! capability transfer, `FileObject -> VmObject` export, and zero-copy `spawn`.

const abi = @import("cater_abi");
const posix_wrap = @import("posix.zig");

/// Public wire records and call numbers used by the SDK wrappers.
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

/// Read a memory resource snapshot by the same index used for pciInfo.
pub fn pciResources(index: u64, info: *native.PciResources) i64 {
    return posix_wrap.syscall2(native.Sys.pci_resources, index, @intFromPtr(info));
}

/// Query the transport, vector and queue selected at probe time.
pub fn pciInterrupt(index: u64, info: *native.PciInterrupt) i64 {
    return posix_wrap.syscall2(native.Sys.pci_interrupt, index, @intFromPtr(info));
}

/// Read one active interrupt route in registration order. Zero ends the list.
pub fn irqInfo(index: u64, info: *native.IrqInfo) i64 {
    return posix_wrap.syscall2(native.Sys.irq_info, index, @intFromPtr(info));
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

const Endpoint = @import("inet.zig").Endpoint;
const Address6 = abi.ipv6.Address;
const resolver = @import("resolver.zig");

fn localhost(host: []const u8) bool {
    const ascii = @import("std").ascii;
    return ascii.eqlIgnoreCase(host, "localhost") or ascii.eqlIgnoreCase(host, "localhost.");
}

const Server = struct { endpoint: Endpoint, index: u32 };

fn serverFor(prefer_v6: bool, index: u32) !Server {
    // Keep the chosen resolver on its advertising interface, including
    // identical private DNS addresses behind separate gateways.
    var fallback: ?Server = null;
    for (0..abi.net_link.capacity) |slot| {
        const id = abi.net_link.indexForSlot(slot);
        if (index != 0 and id != index) continue;
        var link: native.LinkInfo = .{};
        if (linkInfo(id, &link) < 0 or link.flags & 1 == 0) continue;
        const info = link.ipv6;
        if (link.config.dns != 0) {
            const server = Server{ .endpoint = .init4(link.config.dns, 53), .index = id };
            if (!prefer_v6) return server;
            if (fallback == null) fallback = server;
        }
        if (!info.dns.isAny() and info.link_state == .preferred and
            (info.dns.isLinkLocal() or info.global_state == .preferred or info.global_state == .deprecated))
        {
            const server = Server{ .endpoint = .init6(info.dns, 53, if (info.dns.isLinkLocal()) id else 0), .index = id };
            if (prefer_v6) return server;
            if (fallback == null) fallback = server;
        }
    }
    return fallback orelse error.NoDnsServer;
}

/// Resolve a hostname to an IPv4 address, preferring a DHCP resolver.
pub fn resolve(host: []const u8) !u32 {
    return resolveOn(host, 0);
}

/// Restrict DNS to one interface when index is nonzero.
pub fn resolveOn(host: []const u8, index: u32) !u32 {
    if (localhost(host)) return native.loopback_address;
    const server = try serverFor(false, index);
    return resolver.lookupOn(u32, host, server.endpoint, server.index);
}

/// Resolve an AAAA record, preferring an advertised IPv6 resolver.
pub fn resolve6(host: []const u8) !Address6 {
    return resolve6On(host, 0);
}

/// Use the selected link's RDNSS or DHCP server for an AAAA lookup.
pub fn resolve6On(host: []const u8, index: u32) !Address6 {
    if (localhost(host)) return .loopback;
    const server = try serverFor(true, index);
    return resolver.lookupOn(Address6, host, server.endpoint, server.index);
}

/// Decode a scoped literal locally or ask for an AAAA record.
pub fn resolveScoped(host: []const u8) !@import("ipv6.zig").Scoped {
    return resolveScopedOn(host, 0);
}

/// A device can supply a missing link-local scope but cannot replace one.
pub fn resolveScopedOn(host: []const u8, index: u32) !@import("ipv6.zig").Scoped {
    if (@import("ipv6.zig").parseScoped(host)) |ip| {
        if (index != 0 and ip.scope != 0 and ip.scope != index) return error.InvalidName;
        if (index != 0 and ip.scope == 0 and ip.address.scoped()) return .{ .address = ip.address, .scope = index };
        if (ip.address.mapped() != null) return error.InvalidName;
        return ip;
    }
    if (@import("std").mem.indexOfAny(u8, host, ":%") != null or @import("ipv4.zig").parse(host) != null)
        return error.InvalidName;
    const address = try resolve6On(host, index);
    return .{ .address = address, .scope = if (address.scoped()) index else 0 };
}

/// Accept a numeric literal or resolve the requested address family.
pub fn resolveEndpoint(host: []const u8, port: u16, v6: bool) !Endpoint {
    return resolveEndpointOn(host, port, v6, 0);
}

/// Parse a literal or use DNS from the selected device.
pub fn resolveEndpointOn(host: []const u8, port: u16, v6: bool, index: u32) !Endpoint {
    if (Endpoint.parse(host, port)) |numeric| {
        if (v6 and numeric != .v6) return error.InvalidName;
        return numeric;
    }
    if (@import("std").mem.indexOfScalar(u8, host, ':') != null) return error.InvalidName;
    if (v6) return .init6(try resolve6On(host, index), port, 0);
    return .init4(try resolveOn(host, index), port);
}

/// Query a specific IPv4 resolver for an A record.
pub fn lookup(host: []const u8, server: u32, port: u16) !u32 {
    return resolver.lookup(u32, host, .init4(server, port));
}

/// Query a specific IPv4 or IPv6 resolver for an AAAA record.
pub fn lookup6(host: []const u8, server: Endpoint) !Address6 {
    return resolver.lookup(Address6, host, server);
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

/// Inspect a live Ethernet adapter or loopback by packet-info index.
pub fn linkInfo(index: u32, info: *native.LinkInfo) i64 {
    return posix_wrap.syscall2(native.Sys.link_info, index, @intFromPtr(info));
}

/// Copy IPv6 neighbors learned on a single Ethernet interface.
pub fn linkNeighbors(index: u32, records: []native.Neighbor6) i64 {
    return posix_wrap.syscall3(native.Sys.link_neighbors, index, @intFromPtr(records.ptr), records.len);
}

/// Send one IPv4 echo on a named link. Index zero selects the usual route.
pub fn pingOn(index: u32, address: u32) i64 {
    if (index == 0) return ping(address);
    return posix_wrap.syscall2(native.Sys.link_ping, index, address);
}

/// Keep the outgoing device separate from any explicit IPv6 scope.
pub fn ping6On(index: u32, address: Address6, scope: u32) i64 {
    if (index == 0) return ping6(address, scope);
    return posix_wrap.syscall3(native.Sys.link_ping6, index, @intFromPtr(&address), scope);
}

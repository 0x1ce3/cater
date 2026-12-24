//! Layer 4 Cater Native Object/Capability Syscall Personality (`cater_native`).
//!
//! Serves Cater's dedicated `0xCA7E_0000+` capability namespace directly over
//! `HandleTable`, `VmObject`, `Channel` IPC (with cross-process handle transfer),
//! `FileObject.asVmo()`, native zero-copy `Process.spawnFromVfs()`, and system
//! telemetry (`sys_info`). All user pointers pass through the HHDM `usercopy` API.

const std = @import("std");
const mem = std.mem;
const build_options = @import("build_options");
const mm_slab = @import("../../memory/slab.zig");
const mm_frame = @import("../../memory/frame.zig");
const mm_vmo = @import("../../memory/vmo.zig");
const mm_usercopy = @import("../../memory/usercopy.zig");
const ob_handle = @import("../../objects/handle.zig");
const rights_mod = @import("../../objects/rights.zig");
const channel_mod = @import("../../ipc/channel.zig");
const percpu = @import("../../core/percpu.zig");
const time = @import("../../core/time.zig");
const pci = @import("../../drivers/bus/pci.zig");
const net = @import("../../net/mod.zig");
const proc_mod = @import("../../process/process.zig");
const fd_table_mod = @import("../../process/fd_table.zig");
const power = @import("../../drivers/system/power.zig");
const posix = @import("cater_abi").posix;
const native = @import("cater_abi").native;
const posix_personality = @import("../linux/mod.zig");

const Process = proc_mod.Process;
const Handle = ob_handle.Handle;
const Rights = rights_mod.Rights;
const negErrno = posix.negErrno;

/// Dispatches a Cater Native (`0xCA7E_0000+`) syscall.
/// Separate stack frames keep the 4 KiB scratch buffers of unrelated calls
/// out of the common dispatch path. IRQs can nest on the interrupted thread stack.
pub noinline fn dispatch(proc: *Process, nr: u64, args: [6]u64) i64 {
    return switch (nr) {
        native.Sys.local_sockets => localSockets(proc, args[0], args[1], args[2]),
        native.Sys.local_unlink => localUnlink(proc, args[0]),
        native.Sys.pci_info => pciInfo(proc, args[0], args[1]),
        native.Sys.pci_resources => pciResources(proc, args[0], args[1]),
        native.Sys.pci_interrupt => pciInterrupt(proc, args[0], args[1]),
        native.Sys.irq_info => irqInfo(proc, args[0], args[1]),
        native.Sys.threads => threadInfo(proc, args[0], args[1], args[2]),
        native.Sys.terminals => terminalInfo(proc, args[0], args[1]),
        native.Sys.process_memory => processMemory(proc, args[0], args[1]),
        native.Sys.processes => copySnapshot(proc, args[0], args[1], native.ProcessInfo, native.process_capacity, proc_mod.snapshot),
        native.Sys.net_endpoints => copySnapshot(proc, args[0], args[1], native.EndpointInfo, native.endpoint_capacity, net.endpoints),
        native.Sys.tcp_stats => copySnapshot(proc, args[0], args[1], native.TcpStats, native.tcp_capacity, net.tcpStats),
        native.Sys.net_info => netInfo(proc, args[0], false),
        native.Sys.net_config => netInfo(proc, args[0], true),
        native.Sys.loopback_info => networkSnapshot(proc, args[0], native.LoopbackInfo, net.loopbackInfo),
        native.Sys.ipv6_info => networkSnapshot(proc, args[0], native.Ipv6Info, net.ipv6Info),
        native.Sys.neighbors6 => copySnapshot(proc, args[0], args[1], native.Neighbor6, native.neighbor_capacity, net.neighbors6),
        native.Sys.udp6_info => copySnapshot(proc, args[0], args[1], native.Udp6Info, native.udp6_capacity, net.udp6Info),
        native.Sys.ping6 => ping6(proc, args[0], args[1], 0),
        native.Sys.link_info, native.Sys.link_neighbors, native.Sys.link_ping, native.Sys.link_ping6 => linkCall(proc, nr, args),
        native.Sys.group_stats => networkSnapshot(proc, args[0], native.GroupStats, net.groupStats),
        native.Sys.udp_groups => copySnapshot(proc, args[0], args[1], native.GroupInfo, native.udp_capacity, net.udpGroups),
        native.Sys.udp_exchange => udpExchange(proc, args),
        native.Sys.tcp_connect => tcpConnect(proc, args[0], args[1]),
        native.Sys.tcp6_info => copySnapshot(proc, args[0], args[1], native.Tcp6Info, native.tcp6_capacity, net.tcp6Info),
        native.Sys.tcp_connect6 => tcpConnect6(proc, args[0], args[1], args[2]),
        native.Sys.tcp_write, native.Sys.tcp_read, native.Sys.tcp_shutdown => tcpIo(proc, nr, args),
        native.Sys.net_ping => netPing(args[0]),
        native.Sys.sys_info => sysInfo(proc, args[0]),
        native.Sys.system_stats => systemStats(proc, args[0], args[1], args[2]),
        native.Sys.io_stats => ioStats(proc, args[0]),
        native.Sys.vmo_create => sysVmoCreate(proc, args[0]),
        native.Sys.vmo_map => sysVmoMap(proc, args[0], args[1], args[2]),
        native.Sys.vmo_read => sysVmoRead(proc, args[0], args[1], args[2], args[3]),
        native.Sys.vmo_write => sysVmoWrite(proc, args[0], args[1], args[2], args[3]),
        native.Sys.channel_create => sysChannelCreate(proc, args[0]),
        native.Sys.channel_send => sysChannelSend(proc, args[0], args[1]),
        native.Sys.channel_recv => sysChannelRecv(proc, args[0], args[1], args[2]),
        native.Sys.handle_close => sysHandleClose(proc, args[0]),
        native.Sys.handle_dup => sysHandleDup(proc, args[0], args[1]),
        native.Sys.file_as_vmo => sysFileAsVmo(proc, args[0]),
        native.Sys.process_spawn => sysProcessSpawn(proc, args[0], args[1], args[2]),
        native.Sys.debug_poweroff => sysDebugPoweroff(proc, args[0]),
        else => negErrno(.ENOSYS),
    };
}

fn mapNativeError(err: anyerror) i64 {
    return switch (err) {
        error.Interrupted => negErrno(.EINTR),
        error.BadUserPointer => negErrno(.EFAULT),
        error.InvalidHandle, error.BadFd => negErrno(.EBADF),
        error.AccessDenied, error.WrongObjectType, error.PermissionDenied => negErrno(.EACCES),
        error.OutOfMemory, error.TableFull, error.OutOfVirtualSpace, error.ProcessTableFull => negErrno(.ENOMEM),
        error.NoDevice => negErrno(.ENODEV),
        error.NetworkUnreachable => negErrno(.ENETUNREACH),
        error.HostUnreachable => negErrno(.EHOSTUNREACH),
        error.AddressNotAvailable => negErrno(.EADDRNOTAVAIL),
        error.IoError => negErrno(.EIO),
        error.ConnectionRefused => negErrno(.ECONNREFUSED),
        error.ConnectionReset => negErrno(.ECONNRESET),
        error.TimedOut => negErrno(.ETIMEDOUT),
        error.Busy => negErrno(.EBUSY),
        error.NoBufferSpace => negErrno(.ENOBUFS),
        error.WouldBlock => negErrno(.EAGAIN),
        error.PeerClosed => negErrno(.EPIPE),
        error.NotFound => negErrno(.ENOENT),
        error.StackOverflow, error.TooManyArguments => negErrno(.E2BIG),
        error.InvalidSize,
        error.OutOfBounds,
        error.MessageTooLarge,
        error.TooManyHandles,
        error.BufferTooSmall,
        error.HandlesBufferTooSmall,
        error.InvalidRange,
        error.InvalidAlignment,
        => negErrno(.EINVAL),
        else => negErrno(.EINVAL),
    };
}

noinline fn localSockets(proc: *Process, address: u64, capacity: u64, after: u64) i64 {
    var rows: [native.local_page_size]native.LocalSocketInfo = undefined;
    const count = @import("../../net/socket/local.zig").snapshot(after, rows[0..@min(capacity, rows.len)]);
    if (count != 0) mm_usercopy.copyToUser(proc.image.space, address, std.mem.sliceAsBytes(rows[0..count])) catch |err|
        return mapNativeError(err);
    return @intCast(count);
}

fn localUnlink(proc: *Process, raw: u64) i64 {
    const fd = @import("../linux/common.zig").castFd(raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapNativeError(err);
    defer file.release();
    const socket = @import("../../net/socket/mod.zig").Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    const endpoint = socket.localEndpoint() orelse return negErrno(.EOPNOTSUPP);
    const cwd = proc.retainCwd();
    defer if (cwd) |dir| dir.release();
    endpoint.unlink(cwd) catch |err| return mapNativeError(err);
    return 0;
}

fn pciInfo(proc: *Process, index: u64, info_va: u64) i64 {
    const entry = pci.info(index) orelse return 0;
    mm_usercopy.writeUserValue(native.PciInfo, proc.image.space, info_va, &entry) catch |err| return mapNativeError(err);
    return 1;
}

fn pciInterrupt(proc: *Process, index: u64, info_va: u64) i64 {
    const row = @import("../../drivers/bus/pci.zig").interrupt(index) orelse return 0;
    mm_usercopy.writeUserValue(native.PciInterrupt, proc.image.space, info_va, &row) catch |err| return mapNativeError(err);
    return 1;
}

fn irqInfo(proc: *Process, index: u64, info_va: u64) i64 {
    const row = @import("../../drivers/irq/platform.zig").info(index) orelse return 0;
    mm_usercopy.writeUserValue(native.IrqInfo, proc.image.space, info_va, &row) catch |err| return mapNativeError(err);
    return 1;
}

fn pciResources(proc: *Process, index: u64, info_va: u64) i64 {
    const entry = pci.resources(index) orelse return 0;
    mm_usercopy.writeUserValue(native.PciResources, proc.image.space, info_va, &entry) catch |err| return mapNativeError(err);
    return 1;
}

noinline fn copySnapshot(proc: *Process, records_va: u64, capacity: u64, comptime Record: type, comptime limit: usize, comptime collect: anytype) i64 {
    var records: [limit]Record = undefined;
    const count = collect(records[0..@min(capacity, records.len)]) catch |err| return mapNativeError(err);
    if (count != 0) {
        mm_usercopy.copyToUser(proc.image.space, records_va, std.mem.sliceAsBytes(records[0..count])) catch |err| return mapNativeError(err);
    }
    return @intCast(count);
}

fn networkSnapshot(proc: *Process, info_va: u64, comptime Record: type, comptime collect: anytype) i64 {
    const info = collect() catch |err| return mapNativeError(err);
    mm_usercopy.writeUserValue(Record, proc.image.space, info_va, &info) catch |err| return mapNativeError(err);
    return 0;
}

noinline fn linkCall(proc: *Process, nr: u64, args: [6]u64) i64 {
    const index = std.math.cast(u32, args[0]) orelse return negErrno(.EINVAL);
    if (!net.present(index)) return negErrno(.ENODEV);
    switch (nr) {
        native.Sys.link_info => {
            const info = net.linkInfo(index) catch |err| return mapNativeError(err);
            mm_usercopy.writeUserValue(native.LinkInfo, proc.image.space, args[1], &info) catch |err| return mapNativeError(err);
            return 0;
        },
        native.Sys.link_neighbors => {
            var rows: [native.neighbor_capacity]native.Neighbor6 = undefined;
            const count = net.linkNeighbors(index, rows[0..@min(args[2], rows.len)]) catch |err| return mapNativeError(err);
            if (count != 0) mm_usercopy.copyToUser(proc.image.space, args[1], std.mem.sliceAsBytes(rows[0..count])) catch |err| return mapNativeError(err);
            return @intCast(count);
        },
        native.Sys.link_ping => {
            const ip = std.math.cast(u32, args[1]) orelse return negErrno(.EINVAL);
            const elapsed = net.pingOn(index, ip) catch |err| return mapNativeError(err);
            return @intCast(elapsed);
        },
        native.Sys.link_ping6 => return ping6(proc, args[1], args[2], index),
        else => unreachable,
    }
}

fn ping6(proc: *Process, address: u64, scope: u64, index: u32) i64 {
    if (scope > std.math.maxInt(u32)) return negErrno(.EINVAL);
    const dest = mm_usercopy.readUserValue(@import("cater_abi").ipv6.Address, proc.image.space, address) catch |err| return mapNativeError(err);
    const elapsed = net.ping6On(index, dest, @intCast(scope)) catch |err| return mapNativeError(err);
    return @intCast(elapsed);
}

fn netInfo(proc: *Process, info_va: u64, extended: bool) i64 {
    const snapshot = net.snapshot() catch |err| return mapNativeError(err);
    if (extended) {
        mm_usercopy.writeUserValue(native.NetConfig, proc.image.space, info_va, &snapshot) catch |err| return mapNativeError(err);
    } else {
        mm_usercopy.writeUserValue(native.NetInfo, proc.image.space, info_va, &snapshot.info) catch |err| return mapNativeError(err);
    }
    return 0;
}

noinline fn udpExchange(proc: *Process, args: [6]u64) i64 {
    const target = std.math.cast(u32, args[0]) orelse return negErrno(.EINVAL);
    const port = std.math.cast(u16, args[1]) orelse return negErrno(.EINVAL);
    if (port == 0 or args[3] > native.udp_max_payload) return negErrno(.EINVAL);
    const data = (proc.ioBuffer() catch return negErrno(.ENOMEM))[0..native.udp_max_payload];
    if (args[3] != 0) mm_usercopy.copyFromUser(proc.image.space, data[0..args[3]], args[2]) catch |err| return mapNativeError(err);
    const size = net.udpExchange(target, port, data, args[3]) catch |err| return mapNativeError(err);
    if (size > args[5]) return negErrno(.EINVAL);
    if (size != 0) mm_usercopy.copyToUser(proc.image.space, args[4], data[0..size]) catch |err| return mapNativeError(err);
    return @intCast(size);
}

fn tcpConnect(proc: *Process, address: u64, port_value: u64) i64 {
    const ip = std.math.cast(u32, address) orelse return negErrno(.EINVAL);
    const port = std.math.cast(u16, port_value) orelse return negErrno(.EINVAL);
    if (port == 0) return negErrno(.EINVAL);
    const stream = net.tcpConnect(ip, port) catch |err| return mapNativeError(err);
    return adoptStream(proc, stream);
}

fn tcpConnect6(proc: *Process, address: u64, port_value: u64, scope: u64) i64 {
    const port = std.math.cast(u16, port_value) orelse return negErrno(.EINVAL);
    if (port == 0) return negErrno(.EINVAL);
    const ip = mm_usercopy.readUserValue(@import("cater_abi").ipv6.Address, proc.image.space, address) catch |err| return mapNativeError(err);
    if (ip.isLinkLocal()) {
        if (scope > std.math.maxInt(u32) or scope == native.loopback_index or !net.present(@intCast(scope))) return negErrno(.ENODEV);
    } else if (scope != 0) return negErrno(.EINVAL);
    const stream = net.tcpConnectOn(.{ .v6 = ip }, port, null, false, @intCast(scope)) catch |err| return mapNativeError(err);
    return adoptStream(proc, stream);
}

fn adoptStream(proc: *Process, stream: *net.TcpStream) i64 {
    const handle = proc.handle_table.adopt(&stream.header, .{
        .read = true,
        .write = true,
        .duplicate = true,
        .transfer = true,
    }) catch |err| {
        stream.header.release();
        return mapNativeError(err);
    };
    return @intCast(handle.toU32());
}

const ReadDestination = mm_usercopy.ReadDestination;

noinline fn tcpIo(proc: *Process, nr: u64, args: [6]u64) i64 {
    const raw = std.math.cast(u32, args[0]) orelse return negErrno(.EBADF);
    const read = nr == native.Sys.tcp_read;
    const hdr = proc.handle_table.lookupRetained(Handle.fromU32(raw), .tcp_stream, .{
        .read = read,
        .write = !read,
    }) catch |err| return mapNativeError(err);
    defer hdr.release();
    const stream = hdr.downcast(net.TcpStream, .tcp_stream) orelse return negErrno(.EBADF);
    if (read) {
        const dest = ReadDestination{ .space = proc.image.space, .address = args[1] };
        return @intCast(stream.read(args[2], null, false, dest, ReadDestination.deliver) catch |err| return mapNativeError(err));
    }
    if (nr == native.Sys.tcp_shutdown) {
        _ = stream.write(null) catch |err| return mapNativeError(err);
        return 0;
    }
    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    const data = bounce[0..@min(args[2], bounce.len)];
    if (data.len != 0) mm_usercopy.copyFromUser(proc.image.space, data, args[1]) catch |err| return mapNativeError(err);
    return @intCast(stream.write(data) catch |err| return mapNativeError(err));
}

fn netPing(target: u64) i64 {
    const ip = std.math.cast(u32, target) orelse return negErrno(.EINVAL);
    const rtt = net.ping(ip) catch |err| return mapNativeError(err);
    return @intCast(rtt);
}

noinline fn terminalInfo(proc: *Process, address: u64, capacity: u64) i64 {
    var rows: [native.terminal_capacity]native.TerminalInfo = undefined;
    const n = @import("../../tty/pty.zig").snapshot(rows[0..@min(capacity, rows.len)]);
    if (n != 0) mm_usercopy.copyToUser(proc.image.space, address, mem.sliceAsBytes(rows[0..n])) catch |err| return mapNativeError(err);
    return @intCast(n);
}

noinline fn threadInfo(proc: *Process, pid: u64, address: u64, capacity: u64) i64 {
    if (pid > std.math.maxInt(u32)) return negErrno(.ESRCH);
    // The maximum record set fills a page. Keep it off the syscall stack.
    const alloc = mm_slab.allocator();
    const rows = alloc.alloc(native.ThreadInfo, @min(capacity, native.thread_capacity)) catch return negErrno(.ENOMEM);
    defer alloc.free(rows);
    const n = proc_mod.threads(proc, @intCast(pid), rows) catch return negErrno(.ESRCH);
    if (n != 0) mm_usercopy.copyToUser(proc.image.space, address, mem.sliceAsBytes(rows[0..n])) catch |err| return mapNativeError(err);
    return @intCast(n);
}

fn processMemory(proc: *Process, pid: u64, dest: u64) i64 {
    if (pid > std.math.maxInt(u32)) return negErrno(.ESRCH);
    const sample = proc_mod.accounting.memory(proc, @intCast(pid)) catch return negErrno(.ESRCH);
    mm_usercopy.writeUserValue(native.ProcessMemory, proc.image.space, dest, &sample) catch |err| return mapNativeError(err);
    return 0;
}

fn ioStats(proc: *Process, dest: u64) i64 {
    const counters = @import("../../core/sched/scheduler.zig").currentThread().io_stats;
    mm_usercopy.writeUserValue(native.IoStats, proc.image.space, dest, &counters) catch |err| return mapNativeError(err);
    return 0;
}

noinline fn systemStats(proc: *Process, info_va: u64, address: u64, capacity: u64) i64 {
    const alloc = mm_slab.allocator();
    const rows = alloc.alloc(native.monitor.Cpu, @min(capacity, percpu.max_cpus)) catch return negErrno(.ENOMEM);
    defer alloc.free(rows);
    var info: native.monitor.System = undefined;
    const n = @import("../../process/monitor.zig").sample(&info, rows);
    mm_usercopy.writeUserValue(native.monitor.System, proc.image.space, info_va, &info) catch |err| return mapNativeError(err);
    if (n != 0) mm_usercopy.copyToUser(proc.image.space, address, mem.sliceAsBytes(rows[0..n])) catch |err| return mapNativeError(err);
    return @intCast(n);
}

fn sysInfo(proc: *Process, info_va: u64) i64 {
    const pmm = mm_frame.globalStats();
    const snapshot = native.SysInfo{
        .version_major = @import("../../core/identity.zig").major,
        .version_minor = @import("../../core/identity.zig").minor,
        .cpu_count = percpu.totalCount(),
        .online_cpus = percpu.onlineCount(),
        .uptime_us = time.uptimeUs(),
        .total_frames = pmm.managed_usable_frames,
        .free_frames = pmm.free_frames,
        .active_processes = proc_mod.activeCount(),
    };
    mm_usercopy.writeUserValue(native.SysInfo, proc.image.space, info_va, &snapshot) catch |e|
        return mapNativeError(e);
    return 0;
}

fn sysVmoCreate(proc: *Process, size_bytes: u64) i64 {
    if (size_bytes == 0 or size_bytes > 16 * 1024 * 1024) return negErrno(.EINVAL);
    const vmo = mm_vmo.VmObject.createAnonymous(mm_slab.allocator(), @intCast(size_bytes)) catch |e|
        return mapNativeError(e);
    const handle = proc.handle_table.adopt(&vmo.header, Rights.default_vmo) catch |e| {
        vmo.release();
        return mapNativeError(e);
    };
    return @intCast(handle.toU32());
}

fn sysVmoMap(proc: *Process, handle_raw: u64, length_raw: u64, prot_raw: u64) i64 {
    const prot: u32 = @truncate(prot_raw);
    const is_r = (prot & posix.PROT_READ) != 0;
    const is_w = (prot & posix.PROT_WRITE) != 0;
    const is_x = (prot & posix.PROT_EXEC) != 0;
    if (is_w and is_x) return negErrno(.EACCES);

    var req_rights = Rights{ .map = true };
    if (is_r) req_rights.read = true;
    if (is_w) req_rights.write = true;
    if (is_x) req_rights.execute = true;

    const handle = Handle.fromU32(@truncate(handle_raw));
    const hdr = proc.handle_table.lookupRetained(handle, .vm_object, req_rights) catch |e|
        return mapNativeError(e);
    defer hdr.release();

    const vmo = mm_vmo.VmObject.fromHeader(hdr) orelse return negErrno(.EBADF);
    const va = proc.image.space.mapVmo(vmo, @intCast(length_raw), .{ .read = is_r or is_w, .write = is_w, .execute = is_x }, proc.limits.memory()) catch |e|
        return mapNativeError(e);
    return @intCast(va);
}

noinline fn sysVmoRead(proc: *Process, handle_raw: u64, offset: u64, dst_va: u64, len_raw: u64) i64 {
    const handle = Handle.fromU32(@truncate(handle_raw));
    const hdr = proc.handle_table.lookupRetained(handle, .vm_object, .{ .read = true }) catch |e|
        return mapNativeError(e);
    defer hdr.release();

    const vmo = mm_vmo.VmObject.fromHeader(hdr) orelse return negErrno(.EBADF);
    if (offset > vmo.size_bytes) return negErrno(.EINVAL);
    const max_len: usize = @intCast(@min(len_raw, vmo.size_bytes - offset));

    var bounce: [4096]u8 = undefined;
    var done: usize = 0;
    while (done < max_len) {
        const chunk = @min(bounce.len, max_len - done);
        vmo.readBytes(@as(usize, @intCast(offset)) + done, bounce[0..chunk]) catch |e| return mapNativeError(e);
        mm_usercopy.copyToUser(proc.image.space, dst_va + done, bounce[0..chunk]) catch |e|
            return mapNativeError(e);
        done += chunk;
    }
    return @intCast(done);
}

noinline fn sysVmoWrite(proc: *Process, handle_raw: u64, offset: u64, src_va: u64, len_raw: u64) i64 {
    const handle = Handle.fromU32(@truncate(handle_raw));
    const hdr = proc.handle_table.lookupRetained(handle, .vm_object, .{ .write = true }) catch |e|
        return mapNativeError(e);
    defer hdr.release();

    const vmo = mm_vmo.VmObject.fromHeader(hdr) orelse return negErrno(.EBADF);
    if (offset > vmo.size_bytes or len_raw > vmo.size_bytes - offset) return negErrno(.EINVAL);
    const total_len: usize = @intCast(len_raw);

    var bounce: [4096]u8 = undefined;
    var done: usize = 0;
    while (done < total_len) {
        const chunk = @min(bounce.len, total_len - done);
        mm_usercopy.copyFromUser(proc.image.space, bounce[0..chunk], src_va + done) catch |e|
            return mapNativeError(e);
        vmo.writeBytes(@as(usize, @intCast(offset)) + done, bounce[0..chunk]) catch |e| return mapNativeError(e);
        done += chunk;
    }
    return @intCast(done);
}

fn sysChannelCreate(proc: *Process, out_pair_va: u64) i64 {
    const pair = channel_mod.Channel.createPair(mm_slab.allocator()) catch |e| return mapNativeError(e);
    const h0 = proc.handle_table.adopt(&pair.ep0.header, Rights.default_channel) catch |e| {
        pair.ep0.release();
        pair.ep1.release();
        return mapNativeError(e);
    };
    const h1 = proc.handle_table.adopt(&pair.ep1.header, Rights.default_channel) catch |e| {
        proc.handle_table.close(h0) catch {};
        pair.ep1.release();
        return mapNativeError(e);
    };

    const raw_pair = [2]u32{ h0.toU32(), h1.toU32() };
    mm_usercopy.copyToUser(proc.image.space, out_pair_va, mem.asBytes(&raw_pair)) catch |e| {
        proc.handle_table.close(h1) catch {};
        proc.handle_table.close(h0) catch {};
        return mapNativeError(e);
    };
    return 0;
}

noinline fn sysChannelSend(proc: *Process, chan_handle_raw: u64, msg_va: u64) i64 {
    const msg = mm_usercopy.readUserValue(native.ChannelSendMsg, proc.image.space, msg_va) catch |e|
        return mapNativeError(e);
    if (msg.bytes_len > channel_mod.max_msg_bytes or msg.handles_len > channel_mod.max_msg_handles) {
        return negErrno(.EINVAL);
    }

    const handle = Handle.fromU32(@truncate(chan_handle_raw));
    const hdr = proc.handle_table.lookupRetained(handle, .channel, .{ .write = true }) catch |e|
        return mapNativeError(e);
    defer hdr.release();
    const chan = channel_mod.Channel.fromHeader(hdr) orelse return negErrno(.EBADF);

    var payload_buf: [channel_mod.max_msg_bytes]u8 = undefined;
    const payload_len: usize = @intCast(msg.bytes_len);
    if (payload_len > 0) {
        mm_usercopy.copyFromUser(proc.image.space, payload_buf[0..payload_len], msg.bytes_ptr) catch |e|
            return mapNativeError(e);
    }

    var raw_handles: [channel_mod.max_msg_handles]u32 = undefined;
    var tx_handles: [channel_mod.max_msg_handles]Handle = undefined;
    const h_len: usize = @intCast(msg.handles_len);
    if (h_len > 0) {
        mm_usercopy.copyFromUser(proc.image.space, mem.sliceAsBytes(raw_handles[0..h_len]), msg.handles_ptr) catch |e|
            return mapNativeError(e);
        for (0..h_len) |i| {
            tx_handles[i] = Handle.fromU32(raw_handles[i]);
        }
    }

    chan.write(&proc.handle_table, payload_buf[0..payload_len], tx_handles[0..h_len]) catch |e|
        return mapNativeError(e);
    return 0;
}

noinline fn sysChannelRecv(proc: *Process, chan_handle_raw: u64, msg_va: u64, flags: u64) i64 {
    var msg = mm_usercopy.readUserValue(native.ChannelRecvMsg, proc.image.space, msg_va) catch |e|
        return mapNativeError(e);

    const handle = Handle.fromU32(@truncate(chan_handle_raw));
    const hdr = proc.handle_table.lookupRetained(handle, .channel, .{ .read = true }) catch |e|
        return mapNativeError(e);
    defer hdr.release();
    const chan = channel_mod.Channel.fromHeader(hdr) orelse return negErrno(.EBADF);

    const byte_cap: usize = @intCast(@min(msg.bytes_cap, channel_mod.max_msg_bytes));
    const handle_cap: usize = @intCast(@min(msg.handles_cap, channel_mod.max_msg_handles));
    var byte_buf: [channel_mod.max_msg_bytes]u8 = undefined;
    var rx_handles: [channel_mod.max_msg_handles]Handle = undefined;

    const blocking = (flags & native.CHANNEL_RECV_NONBLOCK) == 0;
    const res = chan.read(
        &proc.handle_table,
        byte_buf[0..byte_cap],
        rx_handles[0..handle_cap],
        blocking,
    ) catch |e| return mapNativeError(e);

    if (res.bytes_read > 0) {
        mm_usercopy.copyToUser(proc.image.space, msg.bytes_ptr, byte_buf[0..res.bytes_read]) catch |e| {
            for (rx_handles[0..res.handles_read]) |h| proc.handle_table.close(h) catch {};
            return mapNativeError(e);
        };
    }

    if (res.handles_read > 0) {
        var raw_handles: [channel_mod.max_msg_handles]u32 = undefined;
        for (0..res.handles_read) |i| raw_handles[i] = rx_handles[i].toU32();
        mm_usercopy.copyToUser(
            proc.image.space,
            msg.handles_ptr,
            mem.sliceAsBytes(raw_handles[0..res.handles_read]),
        ) catch |e| {
            for (rx_handles[0..res.handles_read]) |h| proc.handle_table.close(h) catch {};
            return mapNativeError(e);
        };
    }

    msg.actual_bytes = res.bytes_read;
    msg.actual_handles = res.handles_read;
    mm_usercopy.writeUserValue(native.ChannelRecvMsg, proc.image.space, msg_va, &msg) catch |e|
        return mapNativeError(e);
    return 0;
}

fn sysHandleClose(proc: *Process, handle_raw: u64) i64 {
    const h = Handle.fromU32(@truncate(handle_raw));
    proc.handle_table.close(h) catch |e| return mapNativeError(e);
    return 0;
}

fn sysHandleDup(proc: *Process, handle_raw: u64, rights_mask_raw: u64) i64 {
    const h = Handle.fromU32(@truncate(handle_raw));
    const mask: Rights = @bitCast(@as(u32, @truncate(rights_mask_raw)));
    const new_h = proc.handle_table.duplicate(h, mask) catch |e| return mapNativeError(e);
    return @intCast(new_h.toU32());
}

fn sysFileAsVmo(proc: *Process, fd_raw: u64) i64 {
    const signed: i64 = @bitCast(fd_raw);
    if (signed < 0 or signed >= fd_table_mod.max_fds) return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(@intCast(signed)) catch |e| return mapNativeError(e);
    defer file.release();

    const vmo = file.asVmo() catch |e| return mapNativeError(e);
    const ro_map_rights = Rights.read_only.unionWith(.{
        .map = true,
        .duplicate = true,
        .transfer = true,
    });
    const h = proc.handle_table.adopt(&vmo.header, ro_map_rights) catch |e| {
        vmo.release();
        return mapNativeError(e);
    };
    return @intCast(h.toU32());
}

noinline fn sysProcessSpawn(proc: *Process, path_va: u64, argv_va: u64, envp_va: u64) i64 {
    const gpa = mm_slab.allocator();
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.image.space, path_va, &path_buf) catch |e|
        return mapNativeError(e);

    var argv_list: std.ArrayList([]u8) = .empty;
    defer {
        for (argv_list.items) |s| gpa.free(s);
        argv_list.deinit(gpa);
    }
    var envp_list: std.ArrayList([]u8) = .empty;
    defer {
        for (envp_list.items) |s| gpa.free(s);
        envp_list.deinit(gpa);
    }

    posix_personality.copyUserStringArray(gpa, proc.image.space, argv_va, &argv_list) catch |e|
        return mapNativeError(e);
    posix_personality.copyUserStringArray(gpa, proc.image.space, envp_va, &envp_list) catch |e|
        return mapNativeError(e);

    var argv_slices: [32][]const u8 = undefined;
    for (argv_list.items, 0..) |s, i| argv_slices[i] = s;
    var envp_slices: [32][]const u8 = undefined;
    for (envp_list.items, 0..) |s, i| envp_slices[i] = s;

    const child = proc_mod.spawnFromVfs(
        .{ .parent = proc },
        path,
        argv_slices[0..argv_list.items.len],
        envp_slices[0..envp_list.items.len],
    ) catch |e| return mapNativeError(e);
    return @intCast(child);
}

fn sysDebugPoweroff(proc: *Process, exit_code: u64) i64 {
    if (proc.pid != 1 and !build_options.ktest) {
        // A supervised child leaves the console session before exec.
        // Keep the existing direct-shell ABI for older interactive images.
        const guard = proc_mod.lifecycleLock().lock();
        defer proc_mod.lifecycleLock().unlock(guard);
        if (proc.ppid != 1 or proc.membership.sid != 1 or proc.controlling_tty == null) return negErrno(.EPERM);
    }
    if (exit_code == 0) {
        power.passExit();
    } else {
        power.failExit(@truncate(exit_code));
    }
}

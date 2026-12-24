//! Cater Native Object/Capability syscall ABI constants and wire structures.
//!
//! Layer 0 shared contract imported by both the kernel (`kernel/syscalls/native/mod.zig`)
//! and standalone userspace programs (`userspace/sdk/native.zig`) via `cater_abi`.
//! Occupies the dedicated high syscall namespace (`0xCA7E_0000+`) so native
//! capability operations coexist collision-free alongside Linux POSIX syscalls.

const std = @import("std");

/// Per-CPU and aggregate counters with independent snapshot lifetimes.
pub const monitor = @import("monitor.zig");

/// Start of the collision-free Cater Native syscall namespace.
pub const syscall_base: u64 = 0xCA7E_0000;

/// Cater Native capability, VMO, Channel IPC, and process spawn syscall IDs.
pub const Sys = struct {
    pub const sys_info: u64 = syscall_base + 0x00;
    pub const vmo_create: u64 = syscall_base + 0x01;
    pub const vmo_map: u64 = syscall_base + 0x02;
    pub const vmo_read: u64 = syscall_base + 0x03;
    pub const vmo_write: u64 = syscall_base + 0x04;
    /// Read the calling thread's I/O wait counters.
    pub const io_stats: u64 = syscall_base + 0x05;
    /// Whole-machine totals plus a bounded prefix of per-CPU counters.
    pub const system_stats: u64 = syscall_base + 0x06;
    pub const channel_create: u64 = syscall_base + 0x10;
    pub const channel_send: u64 = syscall_base + 0x11;
    pub const channel_recv: u64 = syscall_base + 0x12;
    pub const handle_close: u64 = syscall_base + 0x20;
    pub const handle_dup: u64 = syscall_base + 0x21;
    pub const file_as_vmo: u64 = syscall_base + 0x30;
    pub const process_spawn: u64 = syscall_base + 0x40;
    /// Copy the process table's public identities and states.
    pub const processes: u64 = syscall_base + 0x41;
    /// Query one process's memory footprint without changing ProcessInfo.
    pub const process_memory: u64 = syscall_base + 0x42;
    /// Read per-thread scheduler and affinity records for one process.
    pub const threads: u64 = syscall_base + 0x43;
    /// Inspect serial and pseudoterminal ownership and queue depths.
    pub const terminals: u64 = syscall_base + 0x44;
    /// Writes a NetInfo snapshot to user memory.
    pub const net_info: u64 = syscall_base + 0x50;
    /// Sends one ICMP echo and returns the round-trip time in microseconds.
    pub const net_ping: u64 = syscall_base + 0x51;
    /// Copies the current DHCP configuration and remaining lease time.
    pub const net_config: u64 = syscall_base + 0x52;
    /// Sends one datagram and returns the size of its matching reply.
    pub const udp_exchange: u64 = syscall_base + 0x53;
    /// Actively open an IPv4 TCP stream and return a capability handle.
    pub const tcp_connect: u64 = syscall_base + 0x54;
    /// Write a prefix and return the acknowledged byte count.
    pub const tcp_write: u64 = syscall_base + 0x55;
    /// Read a stream prefix or return zero at orderly EOF.
    pub const tcp_read: u64 = syscall_base + 0x56;
    /// Half-close the write side and wait for acknowledgment.
    pub const tcp_shutdown: u64 = syscall_base + 0x57;
    /// Copy an interface-wide snapshot of TCP connections and UDP bindings.
    pub const net_endpoints: u64 = syscall_base + 0x58;
    /// Copy TCP flow counters, window sizes and retransmission timing.
    pub const tcp_stats: u64 = syscall_base + 0x59;
    /// List local socket records after an exclusive socket ID.
    pub const local_sockets: u64 = syscall_base + 0x5A;
    /// Remove a pathname only while it belongs to its original bound socket.
    pub const local_unlink: u64 = syscall_base + 0x5B;
    /// Copy local IPv4 delivery counters independently of Ethernet.
    pub const loopback_info: u64 = syscall_base + 0x5C;
    /// Copy bound UDP ports with their IPv4 memberships.
    pub const udp_groups: u64 = syscall_base + 0x5D;
    /// Copy aggregate broadcast, multicast and IGMP counters.
    pub const group_stats: u64 = syscall_base + 0x5E;
    /// Copies one read-only PCI inventory entry by enumeration index.
    pub const pci_info: u64 = syscall_base + 0x60;
    /// Copy the memory resources for one PCI inventory entry.
    pub const pci_resources: u64 = syscall_base + 0x61;
    /// Copy a live external interrupt route and claim count.
    pub const irq_info: u64 = syscall_base + 0x62;
    /// Read the active transport and MSI-X binding for this PCI index.
    pub const pci_interrupt: u64 = syscall_base + 0x63;
    /// Copy the IPv6 interface configuration and counters.
    pub const ipv6_info: u64 = syscall_base + 0x68;
    /// Copy the IPv6 neighbor cache under the interface mutex.
    pub const neighbors6: u64 = syscall_base + 0x69;
    /// Exchange one ICMPv6 Echo Request.
    pub const ping6: u64 = syscall_base + 0x6A;
    /// Copy IPv6 datagram endpoints with their ports and queue lengths.
    pub const udp6_info: u64 = syscall_base + 0x6B;
    /// Copy current IPv6 stream tuples and listener queue counts.
    pub const tcp6_info: u64 = syscall_base + 0x6C;
    /// Open an IPv6 stream as a native TCP capability.
    pub const tcp_connect6: u64 = syscall_base + 0x6D;
    /// Read one link by packet-info index, with address and traffic data.
    pub const link_info: u64 = syscall_base + 0x70;
    /// Read one link's IPv6 neighbor cache.
    pub const link_neighbors: u64 = syscall_base + 0x71;
    /// Send an IPv4 echo through a specific interface.
    pub const link_ping: u64 = syscall_base + 0x72;
    /// Send an IPv6 echo through a specific interface.
    pub const link_ping6: u64 = syscall_base + 0x73;
    /// Request a diagnostic shutdown.
    pub const debug_poweroff: u64 = syscall_base + 0xFF;
};

/// Capability rights bitmask constants matching `kernel/objects/rights.zig`.
pub const Rights = struct {
    pub const none: u32 = 0;
    pub const read: u32 = 1 << 0;
    pub const write: u32 = 1 << 1;
    pub const execute: u32 = 1 << 2;
    pub const map: u32 = 1 << 3;
    pub const duplicate: u32 = 1 << 4;
    pub const transfer: u32 = 1 << 5;
    pub const wait: u32 = 1 << 6;
    pub const manage: u32 = 1 << 7;
    pub const all: u32 = 0xFF;
};

/// Flags controlling `channel_recv` blocking behavior.
pub const CHANNEL_RECV_NONBLOCK: u64 = 1 << 0;

/// Maximum number of process records in a single snapshot.
pub const process_capacity = 64;

/// Lifecycle states observable by the userspace process monitor.
pub const ProcessState = enum(u8) { running, stopped, zombie };

/// Maximum live tasks returned by one process query.
pub const thread_capacity = 64;

/// Scheduler states visible in a live task sample.
pub const ThreadState = enum(u8) { ready, running, blocked, sleeping, waiting_io, exiting };

/// Stable task identity, last assigned CPU, allowed mask and scheduling
/// counters. A sleeping task can await migration to its new allowed set.
pub const ThreadInfo = extern struct {
    pid: u32,
    tid: u32,
    cpu: u32,
    state: ThreadState,
    policy: u8,
    nice: i8,
    reset_on_fork: u8,
    allowed: u64,
    migrations: u64,
    user_us: u64,
    system_us: u64,
    voluntary: u64,
    involuntary: u64,
};

test "one process fits in a page of fixed-size thread records" {
    try std.testing.expectEqual(64, @sizeOf(ThreadInfo));
    try std.testing.expectEqual(13, @offsetOf(ThreadInfo, "policy"));
    try std.testing.expectEqual(14, @offsetOf(ThreadInfo, "nice"));
    try std.testing.expectEqual(16, @offsetOf(ThreadInfo, "allowed"));
    try std.testing.expectEqual(4096, thread_capacity * @sizeOf(ThreadInfo));
}

/// Process memory in bytes. Mapping totals describe one image, while the
/// peak is the largest resident count across successful exec operations.
pub const ProcessMemory = extern struct {
    mapped: u64 = 0,
    resident: u64 = 0,
    data: u64 = 0,
    stack: u64 = 0,
    peak_resident: u64 = 0,
};

test "process memory is five 64-bit byte counts independent of process list layout" {
    try std.testing.expectEqual(40, @sizeOf(ProcessMemory));
    try std.testing.expectEqual(32, @offsetOf(ProcessMemory, "peak_resident"));
    try std.testing.expectEqual(0, (ProcessMemory{}).mapped);
}

/// Fixed-size public process record. The name contains only the basename,
/// with no pointers, arguments or residual bytes from earlier images.
pub const ProcessInfo = extern struct {
    pid: u32,
    ppid: u32,
    pgid: u32,
    sid: u32,
    threads: u16,
    state: ProcessState,
    name_len: u8,
    name: [32]u8 = @splat(0),

    /// Replace terminal controls in executable names before display.
    pub fn displayName(self: *const ProcessInfo, buf: *[32]u8) []const u8 {
        const n = @min(self.name_len, self.name.len);
        for (buf[0..n], self.name[0..n]) |*out, byte|
            out.* = if (std.ascii.isPrint(byte)) byte else '?';
        return buf[0..n];
    }
};

test "process snapshots have stable offsets and safe terminal names" {
    const t = std.testing;
    try t.expectEqual(52, @sizeOf(ProcessInfo));
    try t.expectEqual(20, @offsetOf(ProcessInfo, "name"));
    var info = ProcessInfo{ .pid = 2, .ppid = 1, .pgid = 2, .sid = 1, .threads = 1, .state = .running, .name_len = 4 };
    @memcpy(info.name[0..4], "a\x1b\nb");
    var name: [32]u8 = undefined;
    try t.expectEqualStrings("a??b", info.displayName(&name));
    info.name_len = 255;
    try t.expectEqual(32, info.displayName(&name).len);
}

/// Per-thread readiness scans and actual event sleeps since thread creation.
pub const IoStats = extern struct {
    scans: u64 = 0,
    sleeps: u64 = 0,
    notifications: u64 = 0,
    timeouts: u64 = 0,
    avoided_sleeps: u64 = 0,
};

/// System telemetry snapshot populated by `Sys.sys_info`.
pub const SysInfo = extern struct {
    version_major: u32 = 0,
    version_minor: u32 = 0,
    cpu_count: u32 = 0,
    online_cpus: u32 = 0,
    uptime_us: u64 = 0,
    total_frames: u64 = 0,
    free_frames: u64 = 0,
    active_processes: u32 = 0,
    _pad: u32 = 0,
};

/// Boot controller delivering an enabled external interrupt.
pub const IrqKind = enum(u8) {
    plic,
    aplic,
    imsic,
    gicv3,
    ioapic,

    /// Controller name shared by procfs and diagnostics.
    pub fn name(self: IrqKind) []const u8 {
        return switch (self) {
            .plic => "PLIC",
            .aplic => "APLIC",
            .imsic => "APLIC-IMSIC",
            .gicv3 => "GICv3",
            .ioapic => "IOAPIC",
        };
    }
};

/// Maximum number of external sources at boot.
pub const irq_capacity = 2 + @import("../net_link.zig").capacity;

/// Validate a diagnostic selector before looking up the active source.
/// The active route can cover a smaller range than the architecture.
pub fn validIrqSelector(id: u32) bool {
    if (id == 0) return false;
    return switch (@import("guest").arch) {
        .riscv64 => id <= 2047,
        .x86_64 => id < 24 or (id >= 32 and id < 38),
        .aarch64 => id <= 2047 or (id >= 8192 and id <= std.math.maxInt(u16)),
    };
}

/// One active interrupt route. The delivery count is per hardware claim,
/// including shared lines. The physical register addresses stay private.
pub const IrqInfo = extern struct {
    deliveries: u64,
    hart: u64,
    cpu: u32,
    source: u32,
    context: u16,
    wired_limit: u16,
    message_limit: u16,
    kind: IrqKind,
    owners: u8,

    /// The serial input handler is attached.
    pub const serial: u8 = 1;
    /// The entropy queue is attached.
    pub const entropy: u8 = 2;
    /// First network interface. Higher bits identify later adapters.
    pub const ethernet: u8 = 4;

    /// A dedicated device message bypasses all wired gateways.
    pub fn isMessage(self: IrqInfo) bool {
        if (self.source > self.message_limit) return false;
        return switch (self.kind) {
            .imsic => self.source > self.wired_limit,
            .ioapic => self.source >= 32,
            .gicv3 => self.source >= 8192,
            .plic, .aplic => false,
        };
    }

    /// Number of adapters checked when the controller claims this line.
    pub fn networkCount(self: IrqInfo) u8 {
        return @popCount(self.owners / ethernet);
    }

    /// Number of independent devices attached to the interrupt.
    pub fn clients(self: IrqInfo) u8 {
        return @popCount(self.owners);
    }

    /// Emit the same device names for procfs and interrupt diagnostics.
    pub fn writeClients(self: IrqInfo, writer: *std.Io.Writer) !void {
        const names = [_][]const u8{ "uart", "virtio-rng", "eth0", "eth1", "eth2", "eth3" };
        comptime std.debug.assert(names.len == irq_capacity);
        var first = true;
        for (names, 0..) |label, i| {
            if (self.owners & (@as(u8, 1) << @intCast(i)) == 0) continue;
            if (!first) try writer.writeByte(',');
            try writer.writeAll(label);
            first = false;
        }
    }
};

/// Firmware-discovered PCI function. IRQ zero means no routed INTx line.
/// No physical address or configuration-space access crosses the ABI.
pub const PciInfo = extern struct {
    vendor: u16,
    device: u16,
    bus: u8,
    slot: u8,
    function: u8,
    class_code: u8,
    subclass: u8,
    prog_if: u8,
    revision: u8,
    header_type: u8,
    irq: u32,
};

/// Transport selected by the driver at boot. The legacy PciInfo IRQ
/// remains the physical INTx route even when MSI-X is in use.
pub const PciInterrupt = extern struct {
    source: u32 = 0,
    vectors: u16 = 0,
    vector: u16 = unmapped,
    queue: u16 = unmapped,
    mode: Mode = .unbound,
    fallback: Fallback = .none,

    /// No queue or table slot is bound.
    pub const unmapped = 0xffff;
    /// Effective interrupt path of a function claimed by Cater.
    pub const Mode = enum(u8) { unbound, polling, intx, msix };
    /// Reason for routing a VirtIO interrupt over the wired pin.
    pub const Fallback = enum(u8) {
        none,
        absent,
        unavailable,
        invalid,
        rejected,

        /// Stable diagnostic text shared by inventory readers.
        pub fn name(self: Fallback) []const u8 {
            return switch (self) {
                .none => "none",
                .absent => "no MSI-X capability",
                .unavailable => "no IMSIC target",
                .invalid => "unusable MSI-X table",
                .rejected => "MSI-X setup refused",
            };
        }
    };
};

/// Per-function memory resource summary. No physical or bus addresses
/// escape the kernel. A paired BAR has a length in its low slot only.
pub const PciResources = extern struct {
    bars: [6]u64 = @splat(0),
    memory_window: u64 = 0,
    prefetch_window: u64 = 0,
    rom: u64 = 0,
    assigned: u8 = 0,
    wide: u8 = 0,
    prefetch: u8 = 0,
    pending: u8 = 0,
    secondary: u8 = 0,
    subordinate: u8 = 0,
    flags: u8 = 0,
    _reserved: u8 = 0,

    /// A complete measurement and validation succeeded.
    pub const valid: u8 = 1;
    /// The conventional memory forwarding aperture changed.
    pub const memory_changed: u8 = 2;
    /// The prefetchable forwarding aperture changed.
    pub const prefetch_changed: u8 = 4;
    /// The prefetchable aperture supports upper address registers.
    pub const prefetch_wide: u8 = 8;
    /// The kernel numbered this bridge during enumeration.
    pub const bus_assigned: u8 = 16;
};

/// Primary interface snapshot. IPv4 addresses are numeric with the first
/// octet in bits 31..24. The MAC octets are in Ethernet wire order.
pub const NetInfo = extern struct {
    address: u32 = 0,
    gateway: u32 = 0,
    mac: [6]u8 = @splat(0),
    prefix_len: u8 = 0,
    _pad: u8 = 0,
    rx_frames: u64 = 0,
    tx_frames: u64 = 0,
    interrupts: u64 = 0,
};

/// Maximum simultaneous TCP opens, including handshakes and closing streams.
pub const tcp_capacity = 16;
/// Maximum bound UDP endpoints on the primary interface.
pub const udp_capacity = 16;

/// Maximum bound TCP listener sockets, independent of established flows.
pub const listener_capacity = 8;

/// One snapshot can hold every registered TCP and UDP endpoint.
pub const endpoint_capacity = tcp_capacity + udp_capacity + listener_capacity;

/// Observable transport states. A closing stream can still own buffered bytes.
pub const EndpointState = enum(u8) {
    resolving,
    syn_sent,
    established,
    close_wait,
    fin_wait_1,
    fin_wait_2,
    closing,
    closed,
    failed,
    udp_bound,
    listen,
    syn_received,
    udp_connected,
};

/// Pointer-free diagnostic record. Addresses and ports use host byte order.
/// Byte counts exclude TCP control flags. UDP queues also count empty packets.
/// LISTEN rows report ready, backlog and total pending in the queue fields.
pub const EndpointInfo = extern struct {
    local_address: u32,
    remote_address: u32 = 0,
    local_port: u16,
    remote_port: u16 = 0,
    rx_bytes: u16 = 0,
    tx_bytes: u16 = 0,
    peer_window: u16 = 0,
    rx_packets: u16 = 0,
    state: EndpointState,
    retries: u8 = 0,
    /// Saturating count of packets discarded by this UDP endpoint.
    udp_drops: u16 = 0,
};

/// Maximum number of local socket rows copied under one transport lock.
pub const local_page_size = 8;

/// The state describes this endpoint. A queued child has not been accepted.
pub const LocalState = enum(u8) {
    idle,
    bound,
    listen,
    pending,
    connected,
    disconnected,
};

/// Snapshot of a local endpoint. Only the bytes in name[0..name_len] are
/// significant. An abstract name includes its initial zero. No record
/// contains kernel pointers, descriptor numbers or message payload.
pub const LocalSocketInfo = extern struct {
    id: u64,
    peer_id: u64 = 0,
    peer_pid: i32 = 0,
    bytes: u16 = 0,
    files: u16 = 0,
    kind: u8,
    state: LocalState,
    queued: u8,
    capacity: u8,
    shutdown: u8 = 0,
    name_len: u8 = 0,
    name: [108]u8 = @splat(0),
    reserved: [6]u8 = @splat(0),

    /// Format a pathname or an abstract name without writing terminal controls.
    pub fn displayName(self: *const LocalSocketInfo, buf: *[432]u8) []const u8 {
        if (self.name_len == 0) return "-";
        const abstract = self.name[0] == 0;
        var n: usize = @intFromBool(abstract);
        if (abstract) buf[0] = '@';
        const digits = "0123456789abcdef";
        for (self.name[n..self.name_len]) |byte| {
            if (byte >= 0x21 and byte <= 0x7e and byte != '\\' and byte != '@') {
                buf[n] = byte;
                n += 1;
            } else {
                buf[n..][0..4].* = .{ '\\', 'x', digits[byte >> 4], digits[byte & 15] };
                n += 4;
            }
        }
        return buf[0..n];
    }
};

test "local socket display names escape terminal bytes, delimiters and embedded NUL" {
    const t = std.testing;
    var info = LocalSocketInfo{ .id = 3, .kind = 1, .state = .bound, .queued = 0, .capacity = 8 };
    var buf: [432]u8 = undefined;
    try t.expectEqualStrings("-", info.displayName(&buf));
    const abstract = "\x00a\x00b\x1b\\";
    @memcpy(info.name[0..abstract.len], abstract);
    info.name_len = abstract.len;
    try t.expectEqualStrings("@a\\x00b\\x1b\\x5c", info.displayName(&buf));
    info.name = @splat('@');
    info.name_len = 108;
    try t.expectEqual(buf.len, info.displayName(&buf).len);
    try t.expectEqualStrings("\\x40", buf[0..4]);
}

/// One transport snapshot. Counters exclude SYN, FIN and duplicate bytes.
/// Windows and queue depths are measured in bytes. Zero SRTT means no sample.
pub const TcpStats = extern struct {
    endpoint: EndpointInfo,
    acked: u64,
    received: u64,
    srtt_us: u32,
    rto_us: u32,
    cwnd: u16,
    threshold: u16,
    sparse: u16,
    peak_flight: u16,
    retransmits: u32,
    reordered: u32,
    probes: u32,
    peer_mss: u16,
    receive_window: u16,
};

/// Maximum unfragmented UDP payload on an Ethernet link with MTU 1500.
pub const udp_max_payload = 1472;

/// Default IPv4 source for the local 127/8 route, in host order.
pub const loopback_address: u32 = 0x7f000001;
/// Ethernet keeps its original packet-info index.
pub const ethernet_index: i32 = @import("../net_link.zig").ethernet;
/// Packet-info index of the software loopback interface.
pub const loopback_index: i32 = @import("../net_link.zig").loopback;

/// Cumulative local IPv4 traffic, counted once per packet without link padding.
pub const LoopbackInfo = extern struct {
    packets: u64 = 0,
    bytes: u64 = 0,
    icmp: u64 = 0,
    udp: u64 = 0,
    tcp: u64 = 0,
    dropped: u64 = 0,
};

/// Maximum number of explicit group and interface pairs per UDP socket.
pub const membership_capacity = 8;

/// One IPv4 group in host order, paired with the ingress interface.
pub const IpMembership = extern struct {
    address: u32 = 0,
    ifindex: i32 = 0,
};

/// One copied UDP binding and its group settings. A port of zero means
/// the application has joined at least one group before binding.
pub const GroupInfo = extern struct {
    local_address: u32 = 0,
    local_port: u16 = 0,
    multicast_ttl: u8 = 1,
    count: u8 = 0,
    output_address: u32 = 0,
    output_index: i32 = 0,
    broadcast: u8 = 0,
    reuse: u8 = 0,
    loop: u8 = 1,
    all: u8 = 1,
    memberships: [membership_capacity]IpMembership = @splat(.{}),
};

/// IPv4 broadcast and multicast counters. Wire and local copies are distinct.
pub const GroupStats = extern struct {
    broadcast_tx: u64 = 0,
    broadcast_rx: u64 = 0,
    multicast_tx: u64 = 0,
    multicast_rx: u64 = 0,
    local: u64 = 0,
    delivered: u64 = 0,
    dropped: u64 = 0,
    queries: u64 = 0,
    reports: u64 = 0,
    leaves: u64 = 0,
};

/// A zero lease indicates that DHCP has not supplied an address yet.
pub const NetConfig = extern struct {
    info: NetInfo = .{},
    dns: u32 = 0,
    lease_seconds: u32 = 0,
};

/// Descriptor passed to `Sys.channel_send`.
pub const ChannelSendMsg = extern struct {
    bytes_ptr: u64 = 0,
    bytes_len: u64 = 0,
    handles_ptr: u64 = 0,
    handles_len: u64 = 0,
};

/// Descriptor passed to `Sys.channel_recv` (kernel updates `actual_*` on success).
pub const ChannelRecvMsg = extern struct {
    bytes_ptr: u64 = 0,
    bytes_cap: u64 = 0,
    handles_ptr: u64 = 0,
    handles_cap: u64 = 0,
    actual_bytes: u64 = 0,
    actual_handles: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(IrqInfo) == 32);
    std.debug.assert(@sizeOf(PciInterrupt) == 12);
    std.debug.assert(@sizeOf(PciInfo) == 16);
    std.debug.assert(@sizeOf(PciResources) == 80);
    std.debug.assert(@sizeOf(EndpointInfo) == 24);
    std.debug.assert(@sizeOf(TcpStats) == 72);
    std.debug.assert(@sizeOf(LocalSocketInfo) == 144);
    std.debug.assert(@offsetOf(LocalSocketInfo, "name") == 30);
    std.debug.assert(@sizeOf(NetInfo) == 40);
    std.debug.assert(@sizeOf(NetConfig) == 48);
    std.debug.assert(@sizeOf(LoopbackInfo) == 48);
    std.debug.assert(@sizeOf(GroupInfo) == 84);
    std.debug.assert(@sizeOf(GroupStats) == 80);
    std.debug.assert(@sizeOf(IoStats) == 40);
    std.debug.assert(@sizeOf(SysInfo) == 48);
    std.debug.assert(@sizeOf(ChannelSendMsg) == 32);
    std.debug.assert(@sizeOf(ChannelRecvMsg) == 48);
}

/// One serial console and up to sixteen simultaneous pseudoterminals.
pub const terminal_capacity = 17;

/// Stable terminal snapshot. Index -1 denotes the serial console. Counts
/// cover committed data and independent opens, excluding descriptor aliases.
pub const TerminalInfo = extern struct {
    index: i32,
    session: u32,
    foreground: u32,
    input_bytes: u32,
    output_bytes: u32,
    slave_opens: u32,
    rows: u16,
    cols: u16,
    canonical: u8,
    echo: u8,
    locked: u8,
    exclusive: u8,
    packet: u8,
    stopped: u8,
    hung_up: u8,
    reserved: u8 = 0,
};

test "terminal snapshot uses a fixed layout and fits in one page" {
    try std.testing.expectEqual(36, @sizeOf(TerminalInfo));
    try std.testing.expectEqual(28, @offsetOf(TerminalInfo, "canonical"));
    try std.testing.expect(terminal_capacity * @sizeOf(TerminalInfo) <= 4096);
}

/// IPv6 address configuration states visible to diagnostic programs.
pub const AddressState6 = enum(u8) { absent, tentative, preferred, deprecated, duplicate };
/// Neighbor cache states, including a short hold after resolution fails.
pub const NeighborState6 = enum(u8) { empty, incomplete, reachable, stale, delay, probe, failed };
/// Maximum neighbors on one link.
pub const neighbor_capacity = 16;
/// IPv6 UDP sockets occupy their own bounded port table.
pub const udp6_capacity = 16;
/// Maximum IPv6 UDP payload on an Ethernet MTU of 1500.
pub const udp6_max_payload = 1452;

const Address6 = @import("../ipv6.zig").Address;

/// IPv6 interface state. Deadlines are absolute uptime microseconds.
pub const Ipv6Info = extern struct {
    link: Address6 = .{},
    global: Address6 = .{},
    router: Address6 = .{},
    prefix: Address6 = .{},
    dns: Address6 = .{},
    valid_until: u64 = 0,
    preferred_until: u64 = 0,
    router_until: u64 = 0,
    dns_until: u64 = 0,
    prefix_until: u64 = 0,
    tx: u64 = 0,
    rx: u64 = 0,
    local: u64 = 0,
    dropped: u64 = 0,
    echo_requests: u64 = 0,
    echo_replies: u64 = 0,
    advertisements: u64 = 0,
    solicitations: u64 = 0,
    duplicates: u64 = 0,
    mld_queries: u64 = 0,
    mld_reports: u64 = 0,
    mld_done: u64 = 0,
    udp_tx: u64 = 0,
    udp_rx: u64 = 0,
    udp_drops: u64 = 0,
    mtu: u16 = 1500,
    link_state: AddressState6 = .absent,
    global_state: AddressState6 = .absent,
    prefix_len: u8 = 0,
    hops: u8 = 64,
    neighbor_count: u8 = 0,
    reserved: u8 = 0,
};

/// One point-in-time link snapshot. MAC addresses and IPv6 addresses are
/// byte arrays. IPv4 addresses and counters are in host order.
pub const LinkInfo = extern struct {
    index: u32 = 0,
    irq: u32 = 0,
    config: NetConfig = .{},
    ipv6: Ipv6Info = .{},
    flags: u32 = 0,
    mtu: u32 = 1500,
};

/// A copied IPv6 cache entry, with no kernel pointers.
pub const Neighbor6 = extern struct {
    address: Address6 = .{},
    deadline: u64 = 0,
    mac: [6]u8 = @splat(0),
    state: NeighborState6 = .empty,
    attempts: u8 = 0,
};

/// IPv6 datagram state in host order except the address octets.
pub const Udp6Info = extern struct {
    local: Address6 = .{},
    peer: Address6 = .{},
    scope: u32 = 0,
    peer_scope: u32 = 0,
    port: u16 = 0,
    peer_port: u16 = 0,
    queued: u8 = 0,
    memberships: u8 = 0,
    drops: u16 = 0,
};

/// IPv6 flows and listeners have a separate, fixed-size namespace.
pub const tcp6_capacity = tcp_capacity + listener_capacity;

/// Ordered IPv6 transport counters. LISTEN rows report ready, backlog
/// and all pending children in rx_bytes, tx_bytes and pending respectively.
pub const Tcp6Info = extern struct {
    local: Address6 = .{},
    peer: Address6 = .{},
    acked: u64 = 0,
    received: u64 = 0,
    srtt_us: u32 = 0,
    rto_us: u32 = 0,
    retransmits: u32 = 0,
    reordered: u32 = 0,
    probes: u32 = 0,
    port: u16 = 0,
    peer_port: u16 = 0,
    rx_bytes: u16 = 0,
    tx_bytes: u16 = 0,
    pending: u16 = 0,
    peer_window: u16 = 0,
    cwnd: u16 = 0,
    peer_mss: u16 = 0,
    receive_window: u16 = 0,
    peak_flight: u16 = 0,
    threshold: u16 = 0,
    sparse: u16 = 0,
    /// Active route or explicit listener binding. Zero is a wildcard.
    ifindex: u16 = 0,
    retries: u8 = 0,
    state: EndpointState,
};

test "IPv6 diagnostic records contain no implicit padding" {
    const t = @import("std").testing;
    try t.expectEqual(248, @sizeOf(Ipv6Info));
    try t.expectEqual(312, @sizeOf(LinkInfo));
    try t.expectEqual(56, @offsetOf(LinkInfo, "ipv6"));
    try t.expectEqual(32, @sizeOf(Neighbor6));
    try t.expectEqual(48, @sizeOf(Udp6Info));
    try t.expectEqual(96, @sizeOf(Tcp6Info));
}

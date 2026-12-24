//! Cater Native ABI network configuration and diagnostics. All records
//! are value copies with explicit byte order and bounded display fields.

const std = @import("std");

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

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
    /// Read basic system identity and resource information.
    pub const sys_info: u64 = syscall_base + 0x00;
    /// Create a virtual memory object and return a handle.
    pub const vmo_create: u64 = syscall_base + 0x01;
    /// Map an object into the caller's address space.
    pub const vmo_map: u64 = syscall_base + 0x02;
    /// Copy bytes from a memory object into a user buffer.
    pub const vmo_read: u64 = syscall_base + 0x03;
    /// Copy bytes from a user buffer into a memory object.
    pub const vmo_write: u64 = syscall_base + 0x04;
    /// Read the calling thread's I/O wait counters.
    pub const io_stats: u64 = syscall_base + 0x05;
    /// Whole-machine totals plus a bounded prefix of per-CPU counters.
    pub const system_stats: u64 = syscall_base + 0x06;
    /// Create a connected pair of channel endpoints.
    pub const channel_create: u64 = syscall_base + 0x10;
    /// Enqueue a message and transfer its attached capabilities.
    pub const channel_send: u64 = syscall_base + 0x11;
    /// Dequeue a message and install received capabilities.
    pub const channel_recv: u64 = syscall_base + 0x12;
    /// Drop a reference from the caller's handle table.
    pub const handle_close: u64 = syscall_base + 0x20;
    /// Create another handle without granting additional rights.
    pub const handle_dup: u64 = syscall_base + 0x21;
    /// Export file contents as a virtual memory object.
    pub const file_as_vmo: u64 = syscall_base + 0x30;
    /// Start a process from an executable memory object.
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
    /// Empty rights mask.
    pub const none: u32 = 0;
    /// Permit reading object contents.
    pub const read: u32 = 1 << 0;
    /// Permit modifying object contents.
    pub const write: u32 = 1 << 1;
    /// Permit executable access to the object.
    pub const execute: u32 = 1 << 2;
    /// Permit address space mappings.
    pub const map: u32 = 1 << 3;
    /// Permit duplication into a second handle.
    pub const duplicate: u32 = 1 << 4;
    /// Permit sending a handle over a channel.
    pub const transfer: u32 = 1 << 5;
    /// Permit waiting on the object.
    pub const wait: u32 = 1 << 6;
    /// Permit object management operations.
    pub const manage: u32 = 1 << 7;
    /// Union of the defined capability rights.
    pub const all: u32 = 0xFF;
};

/// Flags controlling `channel_recv` blocking behavior.
pub const CHANNEL_RECV_NONBLOCK: u64 = 1 << 0;

const process_abi = @import("process.zig");
/// Maximum number of process records in a single snapshot.
pub const process_capacity = process_abi.process_capacity;
/// Lifecycle states observable by the userspace process monitor.
pub const ProcessState = process_abi.ProcessState;
/// Maximum live tasks returned by one process query.
pub const thread_capacity = process_abi.thread_capacity;
/// Scheduler states visible in a live task sample.
pub const ThreadState = process_abi.ThreadState;
/// Stable task identity, last assigned CPU, allowed mask and scheduling
/// counters. A sleeping task can await migration to its new allowed set.
pub const ThreadInfo = process_abi.ThreadInfo;
/// Process memory in bytes. Mapping totals describe one image, while the
/// peak is the largest resident count across successful exec operations.
pub const ProcessMemory = process_abi.ProcessMemory;
/// Fixed-size public process record. The name contains only the basename,
/// with no pointers, arguments or residual bytes from earlier images.
pub const ProcessInfo = process_abi.ProcessInfo;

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

const hardware_abi = @import("hardware.zig");
/// Boot controller delivering an enabled external interrupt.
pub const IrqKind = hardware_abi.IrqKind;
/// Maximum number of external sources at boot.
pub const irq_capacity = hardware_abi.irq_capacity;
/// Validate a diagnostic selector before looking up the active source.
/// The active route can cover a smaller range than the architecture.
pub const validIrqSelector = hardware_abi.validIrqSelector;
/// One active interrupt route. The delivery count is per hardware claim,
/// including shared lines. The physical register addresses stay private.
pub const IrqInfo = hardware_abi.IrqInfo;
/// Firmware-discovered PCI function. IRQ zero means no routed INTx line.
/// No physical address or configuration-space access crosses the ABI.
pub const PciInfo = hardware_abi.PciInfo;
/// Transport selected by the driver at boot. The legacy PciInfo IRQ
/// remains the physical INTx route even when MSI-X is in use.
pub const PciInterrupt = hardware_abi.PciInterrupt;
/// Per-function memory resource summary. No physical or bus addresses
/// escape the kernel. A paired BAR has a length in its low slot only.
pub const PciResources = hardware_abi.PciResources;

const network_abi = @import("network.zig");
/// Primary interface snapshot. IPv4 addresses are numeric with the first
/// octet in bits 31..24. The MAC octets are in Ethernet wire order.
pub const NetInfo = network_abi.NetInfo;
/// Maximum simultaneous TCP opens, including handshakes and closing streams.
pub const tcp_capacity = network_abi.tcp_capacity;
/// Maximum bound UDP endpoints on the primary interface.
pub const udp_capacity = network_abi.udp_capacity;
/// Maximum bound TCP listener sockets, independent of established flows.
pub const listener_capacity = network_abi.listener_capacity;
/// One snapshot can hold every registered TCP and UDP endpoint.
pub const endpoint_capacity = network_abi.endpoint_capacity;
/// Observable transport states. A closing stream can still own buffered bytes.
pub const EndpointState = network_abi.EndpointState;
/// Pointer-free diagnostic record. Addresses and ports use host byte order.
/// Byte counts exclude TCP control flags. UDP queues also count empty packets.
/// LISTEN rows report ready, backlog and total pending in the queue fields.
pub const EndpointInfo = network_abi.EndpointInfo;
/// Maximum number of local socket rows copied under one transport lock.
pub const local_page_size = network_abi.local_page_size;
/// The state describes this endpoint. A queued child has not been accepted.
pub const LocalState = network_abi.LocalState;
/// Snapshot of a local endpoint. Only the bytes in name[0..name_len] are
/// significant. An abstract name includes its initial zero. No record
/// contains kernel pointers, descriptor numbers or message payload.
pub const LocalSocketInfo = network_abi.LocalSocketInfo;
/// One transport snapshot. Counters exclude SYN, FIN and duplicate bytes.
/// Windows and queue depths are measured in bytes. Zero SRTT means no sample.
pub const TcpStats = network_abi.TcpStats;
/// Maximum unfragmented UDP payload on an Ethernet link with MTU 1500.
pub const udp_max_payload = network_abi.udp_max_payload;
/// Default IPv4 source for the local 127/8 route, in host order.
pub const loopback_address = network_abi.loopback_address;
/// Ethernet keeps its original packet-info index.
pub const ethernet_index = network_abi.ethernet_index;
/// Packet-info index of the software loopback interface.
pub const loopback_index = network_abi.loopback_index;
/// Cumulative local IPv4 traffic, counted once per packet without link padding.
pub const LoopbackInfo = network_abi.LoopbackInfo;
/// Maximum number of explicit group and interface pairs per UDP socket.
pub const membership_capacity = network_abi.membership_capacity;
/// One IPv4 group in host order, paired with the ingress interface.
pub const IpMembership = network_abi.IpMembership;
/// One copied UDP binding and its group settings. A port of zero means
/// the application has joined at least one group before binding.
pub const GroupInfo = network_abi.GroupInfo;
/// IPv4 broadcast and multicast counters. Wire and local copies are distinct.
pub const GroupStats = network_abi.GroupStats;
/// A zero lease indicates that DHCP has not supplied an address yet.
pub const NetConfig = network_abi.NetConfig;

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
pub const AddressState6 = network_abi.AddressState6;
/// Neighbor cache states, including a short hold after resolution fails.
pub const NeighborState6 = network_abi.NeighborState6;
/// Maximum neighbors on one link.
pub const neighbor_capacity = network_abi.neighbor_capacity;
/// IPv6 UDP sockets occupy their own bounded port table.
pub const udp6_capacity = network_abi.udp6_capacity;
/// Maximum IPv6 UDP payload on an Ethernet MTU of 1500.
pub const udp6_max_payload = network_abi.udp6_max_payload;
/// IPv6 interface state. Deadlines are absolute uptime microseconds.
pub const Ipv6Info = network_abi.Ipv6Info;
/// One point-in-time link snapshot. MAC addresses and IPv6 addresses are
/// byte arrays. IPv4 addresses and counters are in host order.
pub const LinkInfo = network_abi.LinkInfo;
/// A copied IPv6 cache entry, with no kernel pointers.
pub const Neighbor6 = network_abi.Neighbor6;
/// IPv6 datagram state in host order except the address octets.
pub const Udp6Info = network_abi.Udp6Info;
/// IPv6 flows and listeners have a separate, fixed-size namespace.
pub const tcp6_capacity = network_abi.tcp6_capacity;
/// Ordered IPv6 transport counters. LISTEN rows report ready, backlog
/// and all pending children in rx_bytes, tx_bytes and pending respectively.
pub const Tcp6Info = network_abi.Tcp6Info;

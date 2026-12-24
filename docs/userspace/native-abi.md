# Cater Native ABI

[Wire definitions](../../abi/native/mod.zig) retain their original names.
[Process records](../../abi/native/process.zig), [device records](../../abi/native/hardware.zig)
and [network records](../../abi/native/network.zig) own their layouts. The
[Cater SDK](../../userspace/sdk/native.zig) exposes the wrappers as `cater.native`.
Both dispatchers reuse [bounded argument copies](../../kernel/syscalls/exec_args.zig)
for program launch.

## Cater native capability personality

The [native dispatcher](../../kernel/syscalls/native/mod.zig) owns numbers
starting at `0xCA7E_0000`. Native calls use the [same register assignments](linux-abi.md)
as Linux on the selected guest. The table uses `args[0]` through `args[5]` in register order.

| Syscall | ID | Description |
| :--- | :---: | :--- |
| `sys_info` | `0xCA7E_0000` | Copy `SysInfo` telemetry (version, CPUs, RAM frames, uptime, processes) |
| `vmo_create` / `vmo_map` | `0xCA7E_0001` / `0xCA7E_0002` | Allocate anonymous `VmObject` handle / map into user space with rights check |
| `vmo_read` / `vmo_write` | `0xCA7E_0003` / `0xCA7E_0004` | Read/write VMO contents via `usercopy` respecting capability rights |
| `io_stats` | `0xCA7E_0005` | Copy the calling thread’s [I/O wait counters](files.md#descriptor-flags-and-readiness) to `args[0]` |
| `system_stats` | `0xCA7E_0006` | Copy [system totals](processes.md#system-monitoring) to `args[0]` and up to `args[2]` CPU rows to `args[1]`. Return the number of rows written. |
| `channel_create` | `0xCA7E_0010` | Create paired bidirectional `Channel` capability handles |
| `channel_send` / `channel_recv` | `0xCA7E_0011` / `0xCA7E_0012` | Send/receive inline bytes + transferred capability handles across processes |
| `handle_close` / `handle_dup` | `0xCA7E_0020` / `0xCA7E_0021` | Close handle or duplicate with monotonically attenuated `Rights` |
| `file_as_vmo` | `0xCA7E_0030` | Export open POSIX fd (`FileObject`) as a read-only mappable `VmObject` handle |
| `process_spawn` | `0xCA7E_0040` | Zero-copy native process spawn from VFS without intermediate `fork` |
| `processes` | `0xCA7E_0041` | Copy up to 64 process records to the buffer in `args[0]` (record capacity in `args[1]`) |
| `process_memory` | `0xCA7E_0042` | Read the [memory usage](processes.md#memory-limits) of PID `args[0]` into a 40-byte record at `args[1]` |
| `threads` | `0xCA7E_0043` | Copy [thread records](processes.md#cpu-affinity) for PID `args[0]` to `args[1]` up to capacity `args[2]` and return the count |
| `terminals` | `0xCA7E_0044` | Copy up to `args[1]` [terminal records](terminal.md#pseudoterminals) to `args[0]` and return the count. Each record uses 36 bytes. Index -1 denotes the serial console. |
| `net_info` | `0xCA7E_0050` | Copy a 40-byte `NetInfo` snapshot to the user address in `args[0]` |
| `net_ping` | `0xCA7E_0051` | Send one ICMP echo to the IPv4 address in `args[0]` and return the round-trip time in microseconds |
| `net_config` | `0xCA7E_0052` | Copy a 48-byte `NetConfig` containing the original `NetInfo`, DNS server and remaining lease seconds to `args[0]` |
| `udp_exchange` | `0xCA7E_0053` | Send one UDP datagram and return the number of bytes copied from the first matching response |
| `tcp_connect` | `0xCA7E_0054` | Open a stream to IPv4 address `args[0]` and TCP port `args[1]`. Return a native handle. |
| `tcp_write` | `0xCA7E_0055` | Write a prefix from `args[1]` of up to `args[2]` bytes to handle `args[0]` and return the acknowledged count. |
| `tcp_read` | `0xCA7E_0056` | Read from handle `args[0]` into `args[1]` with capacity `args[2]`. A nonempty read returns zero on orderly EOF. |
| `tcp_shutdown` | `0xCA7E_0057` | Finish writes on handle `args[0]` and wait for acknowledgment. Reads remain available. |
| `net_endpoints` | `0xCA7E_0058` | Copy up to `args[1]` interface endpoints to the array at `args[0]` and return the number of records copied. |
| `tcp_stats` | `0xCA7E_0059` | Copy up to `args[1]` TCP flow records to the array at `args[0]` and return the count. |
| `local_sockets` | `0xCA7E_005A` | Read up to eight local endpoints at `args[0]`, bounded by the capacity in `args[1]`, with IDs strictly greater than `args[2]`. |
| `local_unlink` | `0xCA7E_005B` | Atomically remove the original pathname binding of local socket fd `args[0]` if its inode still matches. |
| `loopback_info` | `0xCA7E_005C` | Copy 48 bytes of [loopback counters](sockets.md#local-ipv4-addresses) to the address in `args[0]` |
| `udp_groups` | `0xCA7E_005D` | Copy up to `args[1]` [UDP group records](sockets.md#broadcast-and-multicast) of 84 bytes to `args[0]` and return the count, at most 16 |
| `group_stats` | `0xCA7E_005E` | Copy 80 bytes of broadcast, multicast, local delivery and IGMP counters to `args[0]` |
| `pci_info` | `0xCA7E_0060` | Copy one 16-byte `PciInfo` entry at index `args[0]` to user address `args[1]` |
| `pci_resources` | `0xCA7E_0061` | Copy the 80-byte `PciResources` entry at index `args[0]` to user address `args[1]` |
| `irq_info` | `0xCA7E_0062` | Copy one 32-byte `IrqInfo` record from registration index `args[0]` to user address `args[1]` |
| `pci_interrupt` | `0xCA7E_0063` | Copy one 12-byte `PciInterrupt` record from PCI index `args[0]` to user address `args[1]` |
| `ipv6_info` | `0xCA7E_0068` | Copy the 248-byte address, lifetime and counter snapshot to `args[0]`. |
| `neighbors6` | `0xCA7E_0069` | Copy up to `args[1]` 32-byte neighbor records to `args[0]` and return the count, at most 16. |
| `ping6` | `0xCA7E_006A` | Send an echo to the 16 address bytes at `args[0]` with zone `args[1]`. Return elapsed microseconds after resolution. |
| `udp6_info` | `0xCA7E_006B` | Copy up to `args[1]` 48-byte UDPv6 records to `args[0]` and return the count, at most 16. |
| `tcp6_info` | `0xCA7E_006C` | Copy up to `args[1]` 96-byte IPv6 stream and listener records to `args[0]` and return the count, at most 24. |
| `tcp_connect6` | `0xCA7E_006D` | Open a native stream using the 16 address bytes at `args[0]`, host-order port `args[1]` and interface zone `args[2]`. |
| `link_info` | `0xCA7E_0070` | Copy one 312-byte `LinkInfo` for index `args[0]` to `args[1]`. Includes flags, MTU, IRQ, IPv4 lease and IPv6 state. |
| `link_neighbors` | `0xCA7E_0071` | Copy up to `args[2]` IPv6 neighbors of Ethernet index `args[0]` to `args[1]`. Return the record count. |
| `link_ping` | `0xCA7E_0072` | Send an IPv4 echo on index `args[0]` to the host-order address in `args[1]`. |
| `link_ping6` | `0xCA7E_0073` | Send an IPv6 echo on index `args[0]` to 16 address bytes at `args[1]` with zone `args[2]`. |
| `debug_poweroff` | `0xCA7E_00FF` | Shut down the guest. On normal boots PID 1 or a direct child in its controlling console session may call this. Other callers receive `EPERM`. |

`pci_info` returns 1 for an entry, 0 at the end of the boot inventory and `-EFAULT` for an invalid output buffer when an entry exists. The read-only record contains the bus, slot, function, vendor and device IDs, class, subclass, programming interface, revision, header type and routed INTx IRQ. A zero IRQ means no route was found. The ABI exposes no configuration writes, BAR addresses or DMA mappings.

`pci_resources` uses the same inventory indexes, return values and error handling. The SDK exposes `native.pciResources` and `lspci -v` displays the result. The six `bars` entries contain sizes in bytes. Only the low slot of a 64-bit BAR has a size. The `wide`, `prefetch`, `assigned` and `pending` masks use one bit per low slot. The last two identify [kernel placement](../subsystems/drivers.md#enumeration-and-resource-ownership) and an outstanding request respectively. Other populated slots retain firmware assignments.

`rom` gives the reserved expansion ROM size. A bridge reports its secondary and subordinate bus numbers and the byte counts in `memory_window` and `prefetch_window`. Bit 0 of `flags` indicates successful resource validation. Bits 1 and 2 identify changes to the ordinary and prefetchable windows. Bit 3 indicates a 64-bit prefetchable window. Bit 4 (`bus_assigned`) marks a kernel-numbered bridge. The low and high bus numbers in `secondary` and `subordinate` are inclusive. The snapshot keeps bus, slot and function order even when the [discovery walk](../subsystems/drivers.md#enumeration-and-resource-ownership) retries a subtree. A clear validation bit means that only the basic inventory can be trusted.

### PCI interrupt inventory

`native.pciInterrupt(index, &record)` uses the same index as `pci_info`. The result is 1 for a record, 0 at the end or a negative errno for a copy failure. `PciInfo.irq` still describes the INTx pin. `PciInterrupt.source` identifies the active interrupt and is zero for polling or unbound functions. The mode distinguishes unbound, polling, INTx and MSI-X. A bound device reports the table size in `vectors`. The zero-based `vector` and `queue` fields use `0xffff` for an absent mapping. `fallback` distinguishes no table, no target, an unusable table and a rejected binding. No address is exposed. Compare [`lspci -v`](../guides/hardware.md#pci-interrupt-modes) against the [active controllers](../subsystems/drivers.md#pci-message-interrupts).

### External interrupt inventory

`native.irqInfo(index, &info)` returns one for a copied record, zero after the last route and a negative errno on copy failure. The index starts at zero and stays stable after boot. `source` is the controller identity. `kind` identifies PLIC, direct APLIC, APLIC-IMSIC, GICv3 or IOAPIC. `cpu` and `hart` identify the same CPU using the kernel index and the firmware hardware ID. `context` is the RISC-V `interrupts-extended` index, Arm redistributor index or x86 APIC ID. `wired_limit` and `message_limit` are inclusive maxima. A zero message limit indicates wired interrupts only. `isMessage()` recognizes a dedicated IMSIC identity, GIC LPI or APIC message source. `owners` uses bit 0 for UART, bit 1 for entropy and bits 2 through 5 for Ethernet devices in interface order. `deliveries` counts claims once per source, including on shared lines. [`irqstat`](../guides/hardware.md#interrupts) and `/proc/interrupts` read counters without consuming hardware interrupts. Two independently read records can reflect different instants.

IPv4 addresses are unsigned 32-bit integers with the first octet in bits 31–24. For example, `10.0.2.2` is `0x0a000202`. The kernel copies the interface snapshot through `usercopy`. The ping call accepts one local or remote unicast address and returns a signed result. A negative result reports `ENODEV` for a missing interface, `EINVAL` for an invalid target, `EBUSY` for a concurrent probe, `ETIMEDOUT` for an unanswered request or `EIO` for a failed device.

A zero lease duration means DHCP is still negotiating. A zero DNS address means the lease supplied no resolver. The original `net_info` ABI remains 40 bytes. Native IPv4 ICMP and UDP requests share one pending exchange on each interface. They return `-EAGAIN` when a required lease is unavailable or the route changes, and `-EBUSY` when the slot is occupied.

`udp_exchange` takes a remote IPv4 address in `args[0]`, a nonzero port in `args[1]`, the request pointer and length in `args[2]` and `args[3]`, and the response pointer and capacity in `args[4]` and `args[5]`. Address and port are numeric values in host byte order. The kernel copies the request before transmission and copies the reply after releasing the network mutex. Invalid user memory returns `-EFAULT`. Requests above 1472 bytes and insufficient reply capacity return `-EINVAL` without partial delivery. A closed local destination returns `-ECONNREFUSED`. The one-second timeout includes ARP. The SDK retains `udpExchange` for native callers. `lookup` and `resolve` use [datagram sockets](sockets.md#ipv4-datagram-sockets).

Each thread lazily allocates its own 4 KiB scratch page for synchronous POSIX I/O. A blocked syscall retains exclusive access until it returns. Keeping this page off the 32 KiB guarded kernel stack leaves space for filesystem journal writes and nested timer traps. CI runs the QEMU suites in debug and safe builds to exercise both code layouts.

## Network diagnostics

`netinfo -a` shows both families and `netinfo -i NAME` selects one interface. `netinfo -6` displays [IPv6 configuration](../subsystems/networking.md#ipv6-discovery-and-routing), router, resolver, echo, UDP and MLD counters and neighbor states. The [native records](../../abi/native/mod.zig) use absolute uptime microseconds for expiry. `netstat -6` lists TCP and UDP separately. A UDP subscription before bind has port zero. Its row includes the scope, queue depth, drops and membership count.

`netstat -6t` uses `tcp6Info` to show live IPv6 streams and listeners. Each `Tcp6Info` holds two address arrays in network order, host-order ports, queue sizes, state and the timing and loss counters below. `NDP` denotes an unresolved neighbor. A listener reports pending children, the number ready to accept and the backlog limit. Both families keep closing streams visible while a FIN is outstanding. An already failed or fully closed stream disappears after its last reference is released, even before the timer recycles its storage.

`netstat -x` uses [`localSockets`](../../userspace/sdk/native.zig) to read local sockets across processes, including unnamed and pending endpoints. Each 144-byte record contains endpoint and peer IDs, the peer PID when known, type, state, queued segments or connections, capacity, unread bytes, queued file count, read and write shutdown flags, and the original bound name. Names escape control bytes, whitespace, backslashes and literal `@` using hexadecimal escapes. Start with ID zero and resume after the last returned ID. Each page is consistent under the transport lock. Across pages the set may change. A closed cursor does not interrupt enumeration.

[`netstat`](../../userspace/apps/network/netstat.zig) calls `netEndpoints` to list TCP listeners, connections and UDP bindings across processes. The kernel snapshots up to 40 [`EndpointInfo`](../../abi/native/mod.zig) records under the interface mutex and releases it before copying the occupied prefix to user memory. Each 24-byte record contains numeric addresses and ports in host byte order, queue byte counts, peer window, queued UDP packet count, state and retry count. No packet contents, kernel pointers or process handles are exported. The TCP send queue excludes SYN and FIN. UDP packet counts include zero-length datagrams. For a `LISTEN` row, `Recv-Q` shows completed connections waiting for acceptance and `Send-Q` shows the backlog limit. The snapshot also reports total pending handshakes and ready children in `rx_packets`. A `SYN_RECV` row denotes a handshake awaiting its final ACK. UDP rows show `BOUND` or `CONNECTED` and the selected remote address. The final two bytes of the record hold the saturating `udp_drops` counter. It includes peer mismatches, queue overflow, packets rejected after read shutdown and stale packets discarded on peer changes. TCP rows show zero in this column.

`netstat -t` calls [`tcpStats`](../../userspace/sdk/native.zig) for up to 16 live TCP flows. Each 72-byte `TcpStats` begins with the unchanged `EndpointInfo`. The kernel copies out a single coherent snapshot. Capacity zero returns zero, and a bad destination for a nonempty result returns `-EFAULT`. Listeners and UDP sockets appear only in the general listing.

| Fields in `netstat -t` | Meaning |
| --- | --- |
| `MSS`, `cwnd`, `ssthresh` | Peer segment limit, congestion window and slow-start threshold in bytes. |
| `peer`, `local`, `flight`, `peak` | Peer and local advertised windows, current and peak unacknowledged payload bytes. |
| `acked`, `received`, `ready`, `sparse` | Total acknowledged and in-order bytes, readable bytes and bytes waiting behind gaps. |
| `srtt`, `rto` | Smoothed round-trip time and current retry interval in microseconds. A zero RTT means no unambiguous measurement yet. |
| `retransmits`, `reordered`, `probes` | Retransmissions, segments that added out-of-order bytes and zero-window probes. A retained byte sent as a probe counts in both probe and retransmission totals. |

## TCP stream handles

The [TCP client](../subsystems/networking.md#tcp-client) takes a nonzero port in host byte order. Call `tcpConnect` with a host-order IPv4 address or `tcpConnect6` with a 16-byte IPv6 address and a scope. Pass zone 1 for a link-local peer and zero otherwise. Both calls return a generation-checked handle with read, write, duplicate and transfer rights. Use `handleClose` on every exit path. A duplicate with only read rights can drain bytes but cannot write or call `tcpShutdown`. One reader and one writer may operate concurrently.

`tcpWrite` waits for acknowledgment of a prefix of up to 4096 bytes across at most eight segments. `tcpWriteAll` loops over the unsent suffix. `tcpRead` returns available contiguous bytes and advances the stream only after usercopy succeeds. A faulting copy returns `-EFAULT` and leaves those bytes available. `tcpShutdown` finishes the local write direction and a subsequent write returns `-EPIPE`. Closing the last reference schedules cleanup even when a process exits without an explicit shutdown.

A refused open returns `-ECONNREFUSED`. A reset after connection returns `-ECONNRESET`. A full table returns `-ENOBUFS`. A second reader or writer on an already busy direction sees `-EBUSY`. A lease change invalidates the connection with `-EAGAIN`. Waits for incoming data or window space time out after eight seconds. An unacknowledged write timeout ends the connection so callers cannot accidentally continue with an ambiguous byte count.

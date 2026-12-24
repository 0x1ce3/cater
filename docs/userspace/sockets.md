# Local and Internet sockets

## Local socket pairs

Use [`socketpair`](https://man7.org/linux/man-pages/man2/socketpair.2.html) with `AF_UNIX`, protocol zero and a type below. Both descriptors refer to independent endpoints. Add `SOCK_NONBLOCK` or `SOCK_CLOEXEC` at creation. Both address queries return only the two-byte family for an unnamed pair. The [SDK](../../userspace/sdk/local.zig) and [`fdcat`](../guides/networking.md#local-sockets) show the complete exchange.

| Type | Data and boundaries |
| --- | --- |
| `SOCK_STREAM` | Each write can make up to 4096 bytes of progress. Reads may return a prefix. Send at least one payload byte with rights. The first consumed byte takes the rights. |
| `SOCK_DGRAM`, `SOCK_SEQPACKET` | Each send queues one record of 0–4096 bytes. Larger sends fail with `EMSGSIZE`. A short receive discards the suffix and reports `MSG_TRUNC`. Passing this flag on input returns the original record length. |

Each direction holds eight segments. A full queue applies backpressure. `O_NONBLOCK` and `MSG_DONTWAIT` return `EAGAIN` when an operation would wait. `SO_RCVTIMEO` and `SO_SNDTIMEO` use relative timevals. An interrupted timed wait returns `EINTR` even with `SA_RESTART`. Use `ppoll` to observe data, space, peer write shutdown (`POLLRDHUP`) and hangup. A closed read direction prevents further peer sends. Already buffered messages remain readable. Suppress `SIGPIPE` on a failed send with `MSG_NOSIGNAL`.

[Local control messages](https://man7.org/linux/man-pages/man7/unix.7.html) use `SOL_SOCKET`. [Message dispatch](../../kernel/syscalls/linux/messages.zig) passes the following operations to the [control parser](../../kernel/syscalls/linux/local_controls.zig) and [transport](../../kernel/net/socket/local.zig).

- `SCM_RIGHTS` shares the same open file description, including its offset and status flags. Send up to 64 descriptors within 1024 bytes of control data. One invalid number fails the whole send. Cyclic socket references fail with `ELOOP`. Exceeding the 64-queue traversal bound gives `ENOBUFS`.
- `SO_PEERCRED` reports the peer identity at pair creation. Enable `SO_PASSCRED` to receive the actual sender's `SCM_CREDENTIALS` after a fork. Explicit credentials must match the caller's process ID and the single supported UID and GID, both zero. A mismatch gives `EPERM`.
- [`recvmsg`](https://man7.org/linux/man-pages/man2/recvmsg.2.html) emits credentials first. It installs only complete descriptor numbers that fit both the control buffer and the receiving table. `MSG_CTRUNC` signals any lost control data. `MSG_CMSG_CLOEXEC` sets close-on-exec on every received descriptor. Each successful `MSG_PEEK` returns fresh descriptors while preserving the message. Close them even when peeking.
- A failed copy to user memory cancels the descriptor reservations and leaves the message available for retry. A normal read without a control buffer consumes the corresponding rights. The SDK's `Received.close` releases all descriptors still owned by that result.

## Named local sockets

Open `socket(AF_UNIX, type, 0)` with any of the three [pair types](#local-socket-pairs). Both forms support descriptor passing and the same queue limits. See [Linux local addresses](https://man7.org/linux/man-pages/man7/unix.7.html), the [Cater SDK](../../userspace/sdk/local.zig) and [shell examples](../guides/networking.md#local-sockets).

| Address | Binding and lifetime |
| --- | --- |
| Family only | `getsockname` returns two bytes for an unnamed endpoint. A two-byte `bind` requests an abstract name with five hexadecimal digits. `SO_PASSCRED` also requests an automatic name on an unbound connect or datagram send. |
| Abstract | The first byte of `sun_path` is zero. The other 0–107 bytes count exactly, including embedded and trailing zeros. Names are scoped to the socket type and disappear on final close. The CLI writes an initial `@` for the first zero. |
| Pathname | Resolve absolute or relative paths from the caller's current directory. Socket inodes work on `/tmp` and ext data volumes. On persistent disks remove a stale path before binding again after a restart. An input pathname can fill all 108 bytes. Address queries include one terminating zero in the reported length, even if the output buffer is shorter. |

Pathnames use `S_IFSOCK`, `DT_SOCK` and mode `0777 & ~umask`. Opening such a path as a regular file returns `ENXIO`. Rename preserves its inode. Unlink removes the name while established connections and accepted files continue to work. A closed socket leaves a stale name until unlink. Binding a taken name gives `EADDRINUSE`. Connecting to a missing path gives `ENOENT`, a stale one gives `ECONNREFUSED`, and a mismatched socket type at a path gives `EPROTOTYPE`. Fat volumes cannot store socket nodes. Cater currently uses a single user and group and has no per-user access checks for socket paths.

For streams and sequenced packets, bind a name and call `listen`. The backlog is clamped to 1–64. A [connect](https://man7.org/linux/man-pages/man2/connect.2.html) to a full queue waits for space within `SO_SNDTIMEO` or returns `EAGAIN` if nonblocking. The client may send before acceptance. A listener becomes readable when a child is ready. [Accept](https://man7.org/linux/man-pages/man2/accept.2.html) uses the listener's nonblocking mode and receive timeout. A full descriptor table or invalid output address leaves the connection available. `accept4` can set `SOCK_NONBLOCK` and `SOCK_CLOEXEC` on the new descriptor. The child inherits the listener's timeouts and credential option at connection time. Peer credentials identify the listening and connecting processes. Shutting down the listener's read side retires pending connections. Accepted endpoints keep operating independently.

Datagrams can use per-message names with `sendto`, `sendmsg` or `sendmmsg`. A connected receiver filters senders by endpoint identity. Select `AF_UNSPEC` to disconnect a named datagram socket. Unnamed senders produce a zero-length source in `recvfrom` or `recvmsg`. A queued message retains its original source name even after the sender closes. Reusing a name cannot redirect a connected or blocked send to another process.

The SDK exposes `local.Address.abstract` and `local.Address.pathname`, `local.socket`, `bind`, `connect`, `accept`, `address`, `sendTo` and `Received.source`. Call `cater.posix.listen` or `cater.posix.disconnect` for family-independent operations. The single-use `fdcat --listen` command calls `cater.native.localUnlink` to remove its original path safely. If the path is relative, cleanup resolves it against the current directory. Manual cleanup may be necessary after termination by a signal.

## Network interfaces

Cater uses [stable names and indexes](../../abi/net_link.zig) for [up to four Ethernet adapters and loopback](../guides/networking.md#multiple-network-interfaces). The [Linux interface queries](https://man7.org/linux/man-pages/man7/netdevice.7.html) accept a 40-byte `ifreq`. Use `SIOCGIFINDEX` and `SIOCGIFNAME` to convert a name or number. `SIOCGIFFLAGS`, `SIOCGIFMTU`, `SIOCGIFTXQLEN`, `SIOCGIFHWADDR`, `SIOCGIFADDR`, `SIOCGIFNETMASK` and `SIOCGIFBRDADDR` return current values. `SIOCGIFCONF` uses a 16-byte `ifconf`. A null buffer asks for the number of bytes needed. A short buffer gets only complete IPv4 records. An unknown interface returns `ENODEV`.

Use [`SO_BINDTODEVICE`](https://man7.org/linux/man-pages/man7/socket.7.html) with a name or `SO_BINDTOIFINDEX` with a 32-bit index on IPv4 and IPv6 datagram and stream sockets. Set the option before binding, joining a group or opening a connection. An empty name or zero index clears it. Once a port or membership exists the selection is fixed. Aliases refer to the same setting. Reading a name requires space for `IFNAMSIZ` and returns the length including NUL, or zero for automatic placement. [SDK calls](../../userspace/sdk/posix.zig) `bindInterface` and `boundInterface` use indexes. A packet selector, scoped destination and explicit device must agree. An invalid combination returns `EINVAL`.

[Network records](https://man7.org/linux/man-pages/man5/proc_pid_net.5.html) are available under `/proc/net`, `/proc/self/net` and the corresponding live process and task directories. Each open captures one [immutable sample](../../kernel/fs/procfs/network.zig). Seeking to zero rereads the same sample. Reopen to refresh it. All tasks share the boot network.

| File | Contents |
| --- | --- |
| `dev` | [Interface statistics](https://docs.kernel.org/networking/statistics.html) in 16 columns. Ethernet bytes include frame headers. Loopback combines both IP families without link headers. Unmeasured error counters stay zero. |
| `if_inet6` | IPv6 address bytes, index, prefix length, scope and address flags in hexadecimal, followed by the interface name. |
| `route` | Direct IPv4 prefixes and default gateways. Destination, next hop and mask use network bytes read as native 32-bit integers. |
| `ipv6_route` | Loopback, link-local, advertised on-link prefixes and usable default routers. Addresses are 32 hexadecimal digits in network order. |
| `arp` | Each adapter's unexpired IPv4 next hop, hardware address and device name. |

## Linux route netlink

Use `socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE)` or `SOCK_DGRAM`. The [routing socket](../../kernel/net/netlink/socket.zig) supports kernel unicast and read-only discovery. A bind to port zero, a connect or the first send assigns a unique port ID, preferring the process ID. A port belongs to the open socket across `dup` and `fork`. Closing the last reference releases it and any queued replies. The kernel peer has port zero and no groups.

The [shared ABI](../../abi/linux/netlink.zig) follows the [Linux netlink envelope](https://man7.org/linux/man-pages/man7/netlink.7.html) and [routing messages](https://man7.org/linux/man-pages/man7/rtnetlink.7.html). Integer fields are native-endian except for IP address bytes. Start each message and attribute at a four-byte boundary. Set `NLM_F_REQUEST` and choose a sequence number. Use `NLM_F_DUMP` to enumerate a table. A one-byte family selector also works for dumps. Family zero includes both address families.

| Request | Single query | Returned data |
| --- | --- | --- |
| `RTM_GETLINK` | Index or `IFLA_IFNAME` | Hardware type, flags, name, address, broadcast, MTU, carrier, state, transmit queue length and 32/64-bit statistics |
| `RTM_GETADDR` | Address with optional index | IPv4, link-local IPv6, SLAAC and loopback addresses with masks, state and lifetimes |
| `RTM_GETROUTE` | Exact `RTA_DST` with optional `RTA_SRC` and `RTA_OIF` | Output device, preferred source, prefix length, table, gateway and metric when present |
| `RTM_GETNEIGH` | Destination and index | Current ARP peer or IPv6 neighbor state, router flag and MAC when resolved |

For a [multipart reply](https://docs.kernel.org/userspace-api/netlink/intro.html), match both sequence and local port ID and drain `NLM_F_MULTI` records through `NLMSG_DONE`. A command error arrives as `NLMSG_ERROR` with a negative errno and the original request. A successful acknowledged single request has error value zero. Link, address, route and neighbor changes and group subscriptions return `EPERM`. There is no user-to-user delivery, policy routing or asynchronous change feed.

A send accepts up to 1024 bytes of complete messages. Malformed envelopes fail with `EINVAL` and oversized sends with `EMSGSIZE`. Each socket queues four transactions. Each transaction fits 6144 bytes and 32 datagrams. Capacity failure returns `ENOBUFS` without queuing a partial transaction. A 2048-byte receive buffer holds any one datagram. A shorter receive discards its unread tail unless `MSG_PEEK` is set. `MSG_TRUNC` can request the full length. A failed copy leaves the datagram available. Readiness, nonblocking I/O, `SO_RCVTIMEO`, vectors and message batches use the same queue.

[Static and dynamic musl](../../userspace/probes/linux/netlink.c) use this interface for `if_nameindex` and `getifaddrs`. The [Cater SDK](../../userspace/sdk/routes.zig) exposes `routes.list(family, index, out)` and `routes.lookup(destination, index)`. Zero selects the automatic interface or all interfaces for a list. The [command examples](../guides/networking.md#route-queries) compare `netinfo -r` with BusyBox `ip`.

## Local IPv4 addresses

Use `127.0.0.1` or `localhost` to reach services inside Cater. The SDK resolves `localhost` directly and musl reads `/etc/hosts`. [Local routes](../subsystems/networking.md#ipv4-loopback) work before DHCP and without a NIC. A missing Ethernet device makes `net_info` and `net_config` return `-ENODEV`. The separate `loopback_info` snapshot always uses a 48-byte `LoopbackInfo` with six 64-bit counters for packets, bytes, ICMP, UDP, TCP and routing drops.

A [local address](https://man7.org/linux/man-pages/man7/ip.7.html) and a port form a binding. Distinct explicit addresses can share a port. A wildcard bind reserves that port across all local addresses. A wildcard active open selects `127.0.0.1` for loopback destinations and the assigned Ethernet address otherwise. Binding a loopback source restricts sends to local routes. A socket accepted on a wildcard listener reports the actual destination, including an alias. See [examples](../guides/networking.md#ipv4-loopback).

## IPv4 stream sockets

The [POSIX SDK](../../userspace/sdk/posix.zig) supports blocking and nonblocking IPv4 TCP clients and [servers](#tcp-listeners). The syscall numbers follow the [Linux generic syscall table](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/unistd.h). See [httpget](../../userspace/apps/network/httpget.zig) for a complete caller.

1. Call [`socket`](https://man7.org/linux/man-pages/man2/socket.2.html) with `AF_INET`, `SOCK_STREAM` and protocol `0` or `IPPROTO_TCP`. Add `SOCK_CLOEXEC` to close this descriptor on a successful `execve`. Add `SOCK_NONBLOCK` to enable [nonblocking I/O](files.md#descriptor-flags-and-readiness).
2. Build the peer with `SockAddrIn.init(address, port)` and pass its address to [`connect`](https://man7.org/linux/man-pages/man2/connect.2.html). Both constructor inputs use host byte order. The 16-byte [IPv4 address structure](https://man7.org/linux/man-pages/man7/ip.7.html) contains a native-endian family, a big-endian port and address, and eight padding bytes. The raw syscall copies 16 to 128 bytes and decodes the first 16.
3. Use `read`, `write` and `writev`. Retry short writes from the first unsent byte, even within a vector. A failed receive copy returns `EFAULT` and leaves the bytes queued for retry. A zero-byte result from a nonempty read indicates EOF.
4. [`shutdown`](https://man7.org/linux/man-pages/man2/shutdown.2.html) affects every descriptor sharing the connection. `SHUT_WR` sends FIN and permits further reads. Later writes fail with `EPIPE`. `SHUT_RD` discards queued input and makes subsequent reads return EOF. `SHUT_RDWR` applies both operations. Close each descriptor with `close`.

For a nonblocking [`connect`](https://man7.org/linux/man-pages/man2/connect.2.html), `EINPROGRESS` means the kernel started the open. Wait for `POLLOUT` or an error and then read `SO_ERROR`. A successful open reports zero. A failed open reports a positive errno. Close the failed socket before retrying with a new one. Closing a pending connection cancels it.

A nonblocking read with no data and no EOF returns `EAGAIN`. A socket `write` returns the number of bytes the kernel retained for transmission. One call accepts at most 4096 bytes across up to eight segments. Earlier unacknowledged data can coexist with new writes while the send ring, peer window and congestion window allow progress. A blocking write waits for that credit. A nonblocking write with no credit returns `EAGAIN`. Wait for `POLLOUT` and retry the unsent suffix. `SHUT_WR` queues FIN after the last data acknowledgment. The receive direction remains open.

`dup`, `dup3` and `fork` share one open file description. Close-on-exec belongs to each descriptor individually. The final file reference releases the [TCP stream](../subsystems/networking.md#tcp-client). `fstat` reports `S_IFSOCK`. Seeking returns `ESPIPE` and file-backed `mmap` returns `ENODEV`.

The interface supports up to 16 TCP flows across native clients, POSIX clients and inbound connections. Unconnected sockets use no slots. A full table returns `ENOBUFS` and the same descriptor can retry after a slot becomes available. Repeating `connect` on a connected socket returns `EISCONN`. A second attempt during an active open returns `EALREADY`. An unconnected read or shutdown returns `ENOTCONN`, and an unconnected write returns `EPIPE`. `connect` and `shutdown` distinguish a closed descriptor (`EBADF`) from an open file of another kind (`ENOTSOCK`).

### Stream messages

`send` and `recv` in the [SDK](../../userspace/sdk/posix.zig) use `sendto` and `recvfrom` with null address arguments. TCP already has a peer. A supplied send destination with nonzero length returns `EISCONN`. The output source length is zero. `MSG_DONTWAIT` applies only to this call, including through aliases. Sends accept `MSG_NOSIGNAL` to report `EPIPE` without delivering `SIGPIPE`. Receives accept `MSG_PEEK` to inspect the current prefix without consuming it or granting window credit.

`sendmsg` and `recvmsg` use the same `MsgHdr` and 64-vector bound as UDP. A TCP call may stop anywhere in a vector, including at the end of the contiguous receive ring span. A send gathers at most 4096 bytes. A receive publishes the payload and all result fields before consuming bytes. A bad destination can leave partial copies in user memory, but a retry still sees the original bytes. A successful TCP receive clears the source length, control length and flags. Unsupported flags and outgoing ancillary data return `EOPNOTSUPP`.

For `sendmmsg` and `recvmmsg`, up to 64 entries share one retained socket. The return value counts entries. Check `msg_len` for the byte count of each. A short send ends the batch, so resume at the unsent suffix of its final entry before sending later entries. A receive batch uses one relative deadline. `MSG_WAITFORONE` switches to nonblocking mode after the first result. A zero-length stream result ends the batch after publishing that entry. With nonempty buffers this denotes EOF. TCP preserves byte order and has no message boundaries.

## TCP listeners

The [echo server](../../userspace/services/echod.zig) demonstrates the complete passive open path. The syscall numbers follow the [Linux generic table](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/unistd.h). The SDK uses the same `SockAddrIn` representation for active and passive opens.

1. Open `socket(AF_INET, SOCK_STREAM, 0)`. Use `bind` to select a local IPv4 address or `INADDR_ANY`. Port zero requests an ephemeral port. A nonlocal address returns `EADDRNOTAVAIL` and a conflicting binding returns `EADDRINUSE`. TCP and UDP have separate port spaces. A client can also bind before `connect`.
2. Call `listen(fd, backlog)`. An unbound socket gets an ephemeral port automatically. Cater supports eight explicit TCP bindings and clamps the queue limit to 1–16. A new limit leaves existing children queued. Use `getsockname` to discover the port.
3. Call [`accept` or `accept4`](https://man7.org/linux/man-pages/man2/accept.2.html) to get a new socket for the oldest completed handshake. Pass a null peer pointer to omit the address. Otherwise supply a 32-bit length pointer as for `getpeername`. `accept4` accepts any combination of `SOCK_NONBLOCK` and `SOCK_CLOEXEC`, including zero. The listener's blocking mode controls the wait. Plain `accept` always returns a blocking child. Other flags return `EINVAL`. Each accepted file inherits the receive timeout. Close-on-exec is set only when requested on the accepted descriptor.
4. Use ordinary stream I/O on each child. Closing the last listener reference discards pending handshakes and unaccepted children. Already accepted streams continue to work and the server port can be rebound.

An empty nonblocking listener returns `EAGAIN` immediately. On a blocking listener `SO_RCVTIMEO` controls the wait for a connection. Expiry returns `EAGAIN`. A full descriptor table returns `EMFILE` before dequeue. The kernel reserves an invisible descriptor before waiting and publishes it after copying the optional peer address. A failed address copy releases the new file and reservation. A datagram socket cannot listen or accept (`EOPNOTSUPP`).

## Socket addresses and options

`getsockname` returns the local address and port of a TCP or UDP socket. Both fields are zero before a TCP bind or open. `getpeername` returns the remote TCP or UDP endpoint or `ENOTCONN` for an unconnected socket. Both syscalls accept a `SockAddrIn` buffer and a pointer to its 32-bit capacity. A short buffer receives a prefix and the returned length is still 16.

The common [socket options](https://man7.org/linux/man-pages/man7/socket.7.html) use `SOL_SOCKET`. UDP also supports [IP-level options](#udp-control-messages). `getsockopt` returns the actual number of bytes copied. Unknown options and attempts to set `SO_TYPE`, `SO_ERROR` or `SO_ACCEPTCONN` return `ENOPROTOOPT`.

| Option | Value | Behavior |
| --- | --- | --- |
| `SO_TYPE` | 32-bit integer | Read-only `SOCK_STREAM` or `SOCK_DGRAM` |
| `SO_ERROR` | 32-bit integer | Read and clear the pending TCP error or UDP port refusal shared by all aliases. A failed user copy preserves the error for retry. |
| `SO_ACCEPTCONN` | 32-bit integer | Read-only, 1 for a listening socket and 0 otherwise |
| `SO_RCVTIMEO` | 16-byte `Timeval` | Seconds and microseconds as signed 64-bit integers. Defaults to eight seconds for TCP and one second for UDP. Zero disables the receive deadline. |

`setReceiveTimeout(fd, us)` accepts microseconds. Each receive samples the shared socket setting at entry, including reads through duplicated or inherited descriptors. An idle read returns `EAGAIN` on expiry and can be retried. The transport has separate handshake and retransmission deadlines. A terminal TCP timeout returns `ETIMEDOUT`.

## IPv6 stream sockets

Use `socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, IPPROTO_TCP)` or protocol zero. Stream calls accept the same [address layout](#ipv6-datagram-sockets) as UDP. Bind to `::` for all local IPv6 addresses. A link-local peer needs the Ethernet zone, which can also come from an explicit link-local bind. IPv4-mapped addresses are unsupported. `IPV6_V6ONLY` returns one and accepts one before binding or connecting. `IPV6_MTU` on a connected stream reports the local or advertised link MTU. `SO_DOMAIN` stays `AF_INET6` across `accept4`.

The [shared stream implementation](../../kernel/net/socket/mod.zig) preserves [listener semantics](#tcp-listeners), vector I/O, `MSG_PEEK`, timeouts and half-close. A nonblocking connect returns `EINPROGRESS` while [neighbor discovery](../subsystems/networking.md#ipv6-discovery-and-routing) or the handshake proceeds. Wait for writability or error and read `SO_ERROR`. A failed copy preserves that error for a later read. A missed neighbor yields `EHOSTUNREACH`, an unavailable route yields `ENETUNREACH` and a peer refusing a SYN yields `ECONNREFUSED`. The two families have independent port reservations and each has room for eight bindings and 16 streams. A connection within the guest uses two stream slots.

The [SDK](../../userspace/sdk/posix.zig) provides `bind6`, `connect6`, `accept6`, `getsockname6` and `getpeername6`. The [Endpoint union](../../userspace/sdk/inet.zig) builds and parses numeric socket addresses. `native.resolveEndpoint` also accepts hostnames and `native.resolve6` returns the first matching AAAA answer. The `resolver.lookup` result type selects A or AAAA regardless of the server family. The [command examples](../guides/networking.md#ipv6-streams-and-dns) cover both.

## IPv6 datagram sockets

Use `socket(AF_INET6, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP)` or protocol zero. Each [Linux IPv6 socket](https://man7.org/linux/man-pages/man7/ipv6.7.html) uses a 28-byte `sockaddr_in6`. The port and 16 address octets are in network order. The final `sin6_scope_id` is a host-order interface index. Use the [owner's index](#network-interfaces) as the zone for a link-local address. A bound device can supply a missing zone. The [address library](../../userspace/sdk/ipv6.zig) accepts a numeric or named suffix and emits compressed [IPv6 text](https://www.rfc-editor.org/rfc/rfc5952.html). Use `::` for a wildcard bind and `::1` for loopback. `IPV6_V6ONLY` stays enabled. Use a separate IPv4 socket for mapped destinations.

The [shared datagram implementation](../../kernel/net/udp/datagram.zig) preserves the IPv4 receive reservation, peer filtering, readiness, timeouts, shutdown and failed-copy rollback rules. IPv6 has its own 16 slots, four receive packets per file and eight memberships per socket. A membership acquired before bind reserves a slot without assigning a port. `SO_REUSEADDR` permits shared bindings when every overlapping socket opts in. `IPV6_JOIN_GROUP` and `IPV6_LEAVE_GROUP` take a 20-byte `ipv6_mreq`. `IPV6_MULTICAST_IF`, `IPV6_MULTICAST_LOOP`, `IPV6_MULTICAST_HOPS` and `IPV6_MULTICAST_ALL` control output and delivery. A zero group hop limit allows local copies only.

Set `IPV6_RECVPKTINFO`, `IPV6_RECVHOPLIMIT`, `IPV6_RECVTCLASS` and `IPV6_RECVORIGDSTADDR` to receive the ingress interface, destination, hop limit, traffic class and original socket address. `SO_TIMESTAMPNS` and `SO_RXQ_OVFL` add arrival time and cumulative drops. The [SDK](../../userspace/sdk/udp6.zig) enables these with `enableInfo` and decodes them with `receive`. Use `send` with [per-message controls](https://www.rfc-editor.org/rfc/rfc3542.html) to override `IPV6_PKTINFO`, `IPV6_HOPLIMIT` and `IPV6_TCLASS`. The same records work with `sendmmsg` and `recvmmsg`.

A cold nonblocking send returns `EAGAIN` and starts [neighbor discovery](../subsystems/networking.md#ipv6-discovery-and-routing) without retaining the payload. Wait for `POLLOUT` and retry. A missing route returns `ENETUNREACH` and a failed lookup returns `EHOSTUNREACH`. With a connected socket `IPV6_MTU` reports the link MTU. Payloads above MTU minus 48 bytes fail with `EMSGSIZE`. A port-unreachable quote matching the last connected transmission raises `ECONNREFUSED` once. Other ICMPv6 errors and path MTU discovery are not implemented.

## IPv4 datagram sockets

Use `socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP)` to open a UDP socket. Protocol `0` selects UDP as well. See the [SDK wrappers](../../userspace/sdk/posix.zig) and [DNS lookup](../../userspace/sdk/native.zig) for a working caller. Cater implements a subset of the [Linux UDP interface](https://man7.org/linux/man-pages/man7/udp.7.html).

- `bind` accepts `INADDR_ANY`, a local IPv4 address, a multicast group or a recognized broadcast address. A zero port requests an ephemeral port. `getsockname` returns the local address and port, both zero before binding. The first successful `connect`, explicit send or receive can bind an unbound socket. The binding and receive queue survive `dup` and `fork` until the final file reference is released.
- [`sendto`](https://man7.org/linux/man-pages/man2/sendto.2.html) takes an optional destination `SockAddrIn` and accepts `MSG_DONTWAIT` and `MSG_NOSIGNAL`. A successful call sends one complete datagram of 0 to 1472 bytes. Larger messages return `EMSGSIZE`. A blocking ARP miss may wait up to one second for the next hop. With `O_NONBLOCK` or `MSG_DONTWAIT`, a cold route triggers an ARP request and returns `EAGAIN` without queuing the payload. Wait for `POLLOUT` before retrying. Sending never waits for the peer's application to respond.
- [`recvfrom`](https://man7.org/linux/man-pages/man2/recvfrom.2.html) returns one packet, including a possible empty packet. A short buffer receives a prefix and discards the tail. `MSG_TRUNC` returns the original packet length. `MSG_PEEK` leaves the packet queued. `MSG_DONTWAIT` or `O_NONBLOCK` returns `EAGAIN` immediately for an empty queue. Otherwise the [receive timeout](#socket-addresses-and-options) applies. A nonempty `read` buffer receives one datagram without source metadata.
- The raw receive syscall accepts a null source pointer. If supplied, the source address uses the same layout as TCP. Pass its capacity through a 32-bit length pointer. The kernel writes at most that many address bytes and returns the full length of 16 through the pointer. A copy fault leaves the packet available for retry.

The [port table](../subsystems/networking.md#udp-sockets) rejects conflicting bindings and DHCP port 68 with `EADDRINUSE`, foreign addresses with `EADDRNOTAVAIL` and a full table with `ENOBUFS`. A repeated bind on the same socket returns `EINVAL`. A send with neither a default peer nor an explicit destination returns `EDESTADDRREQ`.

### Broadcast and multicast

The [Cater SDK](../../userspace/sdk/udp.zig) accepts addresses in host order. Linux callers pass IPv4 addresses in network byte order and interface indexes in native order. A port can be shared only when all overlapping sockets enable [`SO_REUSEADDR`](https://man7.org/linux/man-pages/man7/socket.7.html) before the conflicting bind. Use `cater.udp.reuseAddress` to set this flag. Unicast picks one eligible receiver. Broadcast and multicast can reach several independent queues.

| Option | Behavior |
| --- | --- |
| `SOL_SOCKET / SO_BROADCAST` | `broadcast(fd, true)` enables sending to `255.255.255.255` or the current subnet broadcast. Both `connect` and send check this flag and return `EACCES` without it. Receiving needs no permission. |
| `IP_ADD_MEMBERSHIP`, `IP_DROP_MEMBERSHIP` | `join` and `leave` take a group and an interface. Linux accepts an 8-byte `ip_mreq` or 12-byte [`ip_mreqn`](https://man7.org/linux/man-pages/man2/IP_ADD_MEMBERSHIP.2const.html). The address range is `224.0.0.1` through `239.255.255.255`. |
| `IP_MULTICAST_IF` | `multicastInterface` selects the sending interface. The [Linux option](https://man7.org/linux/man-pages/man2/IP_MULTICAST_IF.2const.html) also accepts a four-byte local address and reads back the selected address. Zero restores automatic selection. |
| `IP_MULTICAST_TTL` | `multicastTtl` sets a separate 0–255 hop limit. Zero keeps delivery local. The default is 1 and a 32-bit −1 resets it. |
| `IP_MULTICAST_LOOP` | `multicastLoop` enables or disables local copies of outgoing multicast. Enabled by default. |
| `IP_MULTICAST_ALL` | `multicastAll(fd, false)` limits this socket to its own subscriptions. The [default](https://man7.org/linux/man-pages/man2/IP_MULTICAST_ALL.2const.html) allows groups joined on the incoming interface by any socket. Local address, port and connected peer filters still apply. |

All `IP_*` options use `IPPROTO_IP`. Use a [device index](#network-interfaces) or a local unicast address to select an interface. Automatic selection uses the bound unicast source when sending, then the leased Ethernet address if available, falling back to loopback. An unknown or inconsistent index returns `ENODEV`. An unavailable address returns `EADDRNOTAVAIL`. Each descriptor alias shares the same outgoing settings and up to eight group/interface pairs. A pre-bind join occupies one UDP table entry but leaves the port at zero. A duplicate join returns `EADDRINUSE`, a missing membership returns `EADDRNOTAVAIL` on leave and a full list returns `ENOBUFS`. Final close releases the subscriptions.

For group traffic `IP_PKTINFO` supplies the receiving unicast address in `ipi_spec_dst` and the actual destination in `ipi_addr`. `IP_RECVORIGDSTADDR` preserves the destination and port. Use [`netstat -g`](../guides/networking.md#broadcast-and-multicast) to see these bindings. The native `udpGroups` and `groupStats` calls return independent snapshots. [Packet delivery](../subsystems/networking.md#ipv4-group-delivery) and [both musl probes](../../userspace/probes/linux/groups.c) cover the error paths and filtering rules.

### Connected UDP

The [`udp` client](../../userspace/apps/network/udp.zig) uses `connect` and `sendmsg`, followed by `read` or `recvmsg`. See the [two-way demo](../guides/networking.md#udp-client-and-server) for host and guest commands.

1. Use [`connect`](https://man7.org/linux/man-pages/man2/connect.2.html) with a valid IPv4 destination and nonzero port. This operation selects a peer without sending a handshake. A wildcard binding reports the selected source address while connected. `getpeername` returns the selected peer.
2. `write`, `writev`, or a send without a destination uses the selected peer. An explicit `sendto` or `sendmsg` destination overrides it for that packet alone. Only incoming datagrams matching both peer address and port enter the receive queue. A valid empty packet is readable and consumes one receive operation.
3. Call `connect` again to change peers. `disconnect(fd)` passes `AF_UNSPEC` and retains the bound port. A change of peer discards stale queued packets and resets direction and error state. A failed change preserves the old association. A reserved packet or error being copied can temporarily return `EBUSY`. Both `dup` and `fork` share the association.
4. On a connected endpoint, `SHUT_RD` lets the reader drain existing packets and then returns EOF. `SHUT_WR` prevents further sends with `EPIPE`. `SHUT_RDWR` reports a hangup. `POLLERR` indicates a pending [ICMP port refusal](../subsystems/networking.md#udp-sockets). `SO_ERROR` or the next transfer consumes it.

### Vectors and batches

Each [`MsgHdr`](../../abi/linux/mod.zig) contains a pointer to at most 64 `IoVec` entries. `IoVec.input` and `IoVec.output` wrap user buffers. [`sendmsg`](https://man7.org/linux/man-pages/man2/sendmsg.2.html) gathers one datagram. The combined payload must fit 1472 bytes. [`recvmsg`](https://man7.org/linux/man-pages/man2/recvmsg.2.html) scatters one packet and updates the optional source length. Short buffers set `msg_flags` to `MSG_TRUNC`. Pass `MSG_TRUNC` as an input flag to return the original length. `MSG_PEEK` retains the packet. A fault copying a later vector or result field also retains the packet. The optional control buffer carries [per-message IPv4 options](#udp-control-messages).

[`sendmmsg`](https://man7.org/linux/man-pages/man2/sendmmsg.2.html) and [`recvmmsg`](https://man7.org/linux/man-pages/man2/recvmmsg.2.html) process up to 64 `MMsgHdr` entries in order. Each entry represents a separate datagram. The return value counts completed messages, including empty ones. Each `msg_len` records a byte count. On partial success retry only the unprocessed suffix. An error on the first message returns a negative errno.

The optional relative `Timespec` is an input shared by the entire receive batch. `MSG_WAITFORONE` waits for the first packet and then drains available packets. `MSG_DONTWAIT` or `O_NONBLOCK` disables waiting. An empty queue at the deadline returns `EAGAIN` if there has been no progress. The four-packet queue still limits how many packets can arrive before a reader must drain it. See [stream messages](#stream-messages) for TCP short counts and EOF.

### UDP control messages

The [SDK](../../userspace/sdk/udp.zig) provides `cater.udp.send`, `enableInfo` and `receive`. A [Linux control message](https://man7.org/linux/man-pages/man3/cmsg.3.html) has a 16-byte header followed by its payload. Headers start at eight-byte offsets. Use `CMSG_SPACE` to allocate and `CMSG_LEN` for the length in the header. The [ABI reader and writer](../../abi/linux/cmsg.zig) accept unaligned buffers and clear output padding.

| Level | Option | Behavior on UDP sockets |
| --- | --- | --- |
| `IPPROTO_IP` | `IP_PKTINFO` | Receive [interface and destination](https://man7.org/linux/man-pages/man2/IP_PKTINFO.2const.html) in a 12-byte `InPktInfo`. Index 2 identifies `127/8`. Assigned addresses keep the owning [interface](#network-interfaces) on local delivery. Both addresses use wire byte order. On send, zero selects the default. An unknown or mismatched interface returns `ENODEV` and an unavailable `ipi_spec_dst` returns `EADDRNOTAVAIL`. |
| `IPPROTO_IP` | `IP_TTL`, `IP_TOS` | Set defaults or override a single send. TTL accepts a 32-bit integer from 1 to 255. A socket setting of −1 restores 64. Per-message type of service accepts an integer or byte from 0 to 255. |
| `IPPROTO_IP` | `IP_RECVTTL`, `IP_RECVTOS` | Return [TTL](https://man7.org/linux/man-pages/man2/IP_RECVTTL.2const.html) as an integer and type of service as one byte in `IP_TTL` and `IP_TOS` records. |
| `IPPROTO_IP` | `IP_RECVORIGDSTADDR` | Return the original local address and port as an `IP_ORIGDSTADDR` record containing `SockAddrIn`. |
| `SOL_SOCKET` | `SO_TIMESTAMP`, `SO_TIMESTAMPNS` | Select a single arrival timestamp format, `Timeval` or `Timespec`. The explicit time64 variants also work. A queued datagram keeps its original arrival time. Readout uses Unix microseconds even after a peek or copy fault. |
| `SOL_SOCKET` | `SO_RXQ_OVFL` | Include the cumulative 32-bit queue overflow count at arrival when nonzero. Peer filtering and a change of peer do not increment it. |

A send accepts up to 256 control bytes. An oversized list returns `EMSGSIZE`. Invalid headers, unsupported kinds and out-of-range per-message values return `EINVAL`. A blocking ARP lookup preserves the selected settings. Each batch entry samples its own options.

A receive writes only the control bytes that fit and reports their length in `msg_controllen`. If fewer than 16 bytes remain for a new record, it omits the record. If a complete header fits, it can return a partial payload with the shortened length. Missing tail padding alone does not set [`MSG_CTRUNC`](https://man7.org/linux/man-pages/man2/recvmsg.2.html). Check that flag separately from payload `MSG_TRUNC`. A peek or failed user copy retains the original arrival time and queue position. An empty datagram carries metadata. A drained socket after read shutdown returns EOF with no controls.

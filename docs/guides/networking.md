# Network commands and local sockets

For examples that use `musl-test` or `dynamic-test`,
boot with `zig build run -Dprobes=true -j1`. Keep any other options shown
for the example. See [boot configurations](../getting-started.md#boot-configurations).

## Local sockets

A process can pass an open file to another process. Try this in the guest.

```sh
fdcat -v /etc/motd
fdcat /bin/fdcat > /tmp/copy
cmp /bin/fdcat /tmp/copy
musl-test --local
dynamic-test --rights
dynamic-test --local-life
```

`fdcat` forks first. The parent opens the file, sends one descriptor over a local sequenced-packet socket and closes its copy. The child verifies the sender's identity and writes the file to standard output. With `-v`, look for the two process IDs, the received descriptor and the byte count on standard error. A successful `cmp` prints nothing.

Two separate programs can meet at a [named local socket](../userspace/sockets.md#named-local-sockets). In this example the shell starts both programs together. The file descriptor travels over the socket. Only the receiver prints the file.

```sh
fdcat --send @demo /etc/motd | fdcat -v --listen @demo
fdcat --send /tmp/handoff /bin/fdcat | fdcat --listen /tmp/handoff > /tmp/copy
cmp /bin/fdcat /tmp/copy
netstat -x
musl-test --unix
dynamic-test --unix-dgram
dynamic-test --unix-life
```

`@demo` is an abstract name. A path under `/tmp` creates a socket directory entry, shown as `s` by `ls`. The receiver waits up to three seconds for one connection. On normal exit or timeout it removes the path only if the entry still belongs to that socket. `netstat -x` lists local endpoints, pending connections, queued data and file counts. An empty listing after the commands confirms both sides closed.

The [local socket SDK](../../userspace/sdk/local.zig) supports stream, datagram and sequenced-packet pairs and named endpoints. Each direction queues up to eight 4096-byte segments. See the [control message rules](../userspace/sockets.md#local-socket-pairs) for descriptor ownership, credentials and truncation.

## Networking

After `zig build run`, try these commands in the guest shell.

```sh
netinfo
netstat
ping
ping 10.0.2.2
nslookup example.com
ping example.com
```

`netinfo` shows local packet counts, the DHCP lease, address, gateway, DNS server and frame counters. The default setup typically assigns `10.0.2.15/24`. With no argument, `ping` probes the virtual gateway. Hostnames default to an A lookup. Use [`-6`](#ipv6-streams-and-dns) to request AAAA. External lookups and ICMP replies depend on the host network.

`httpget` uses a [blocking stream socket](../userspace/sockets.md#ipv4-stream-sockets) to send a plain HTTP/1.0 request and prints the status line, headers and body. It accepts hostnames, IPv4 addresses and bracketed IPv6 addresses. Each family has 16 TCP slots shared between inbound and outbound connections. [`netstat`](../userspace/native-abi.md#network-diagnostics) lists listeners, TCP connections, queue sizes and bound UDP ports. To try it locally, run `python -m http.server 8080 --bind 127.0.0.1 --directory docs` from the repository root in a second host terminal. In the guest, fetch the roadmap through QEMU's default gateway.

```sh
httpget http://10.0.2.2:8080/roadmap.md > /data/roadmap.txt
cat /data/roadmap.txt
```

The [network tests](../subsystems/networking.md#network-tests) use two DHCP subnets and local UDP and TCP servers on host loopback port 53535. A second UDP server uses port 53536. QEMU forwards host loopback TCP port 53536 to guest port 2222 and UDP port 53537 to guest port 2223. Run QEMU tests sequentially on the same host. They need no public DNS access.

### Multiple network interfaces

Start `zig build run -Dnet-links=2` for two separate [QEMU networks](../subsystems/networking.md#multiple-ethernet-links). Use `-Dvirtio-pci=true` for PCI. The normal boot uses one Ethernet device. Up to four can be attached. Loopback remains available with `-Dvirtio-net=false`.

| Name | Index | Guest IPv4 address | Gateway | IPv6 prefix |
| --- | --- | --- | --- | --- |
| `eth0` | 1 | `10.0.2.15/24` | `10.0.2.2` | `fec0::/64` |
| `lo` | 2 | `127.0.0.1/8` | Local | `::1/128` |
| `eth1` | 3 | `10.42.1.42/16` | `10.42.0.2` | `fec1::/64` |
| `eth2` | 4 | `10.43.1.43/16` | `10.43.0.2` | `fec2::/64` |
| `eth3` | 5 | `10.44.1.44/16` | `10.44.0.2` | `fec3::/64` |

In the guest, wait for DHCP and for the IPv6 address to become `preferred`.

```sh
netinfo -a
netinfo -6 -i eth1
ping -I eth1
ping -6 fe80::2%eth1
busybox ifconfig -a
busybox route -n
busybox route -A inet6 -n
busybox arp -an
cat /proc/net/dev
```

`ping`, `nslookup`, `httpget`, `tcp`, `udp`, `echod`, `udpechod` and `muxd` accept `-I NAME` before their other arguments. Use `-I lo` to restrict a service to loopback. A scoped IPv6 address and an explicit interface must agree. Without a selection, the kernel prefers a matching local address, then the longest matching prefix and finally a gateway. See [socket binding and diagnostics](../userspace/sockets.md#network-interfaces).

Run `zig build test-links` and `zig build test-links -Dvirtio-pci=true` separately on the host. Each starts with a loopback-only boot, then tests two Ethernet links with a temporary disk and host loopback port 53535 for TCP and UDP. The PCI test places the second adapter behind a bridge on the same interrupt as the first.

### Route queries

Use `netinfo -r` to list IPv4 routes, `-6` for IPv6 or `-a` for both. Add a numeric destination to see which route the kernel would use. This lookup sends no packet. These examples use the [two-interface setup](#multiple-network-interfaces).

```sh
netinfo -r -a
netinfo -r -6 -i eth1
netinfo -r 10.42.0.2
netinfo -r -i eth1 192.0.2.1
netinfo -r fe80::2%eth1
busybox ip link show dev eth1
busybox ip addr show dev eth1
busybox ip route show dev eth1
busybox ip -6 route get fec1::2
busybox ip neigh show dev eth1
```

For example, `netinfo -r -i eth1 192.0.2.1` prints `192.0.2.1 via 10.42.0.2 dev eth1 src 10.42.1.42 metric 1`. The gateway appears only for a routed destination. A scoped IPv6 destination can name the interface after `%`. Both BusyBox builds use the same [read-only Linux routing sockets](../userspace/sockets.md#linux-route-netlink) as the [Cater SDK](../../userspace/sdk/routes.zig). With no Ethernet, `netinfo -r -a` still lists the local routes.

### IPv4 loopback

Cater can communicate with itself before DHCP completes. For a session without a NIC, start `zig build run -Dvirtio-net=false`. The following commands run entirely inside the guest. Run each server in the background before its client.

```sh
ping localhost
udpechod 2468 1 &
udp --info 127.1.2.3 2468 hello
echod 2469 4 &
tcp --bench localhost 2469 65539 4
netinfo
```

The [loopback route](../subsystems/networking.md#ipv4-loopback) covers `127.0.0.1` through `127.255.255.254` and each assigned DHCP address. Packet information identifies `lo` as interface 2 for `127/8`. A packet to an assigned Ethernet address retains its owning index for replies. Each local TCP connection uses two of the 16 stream slots. A wildcard listener also accepts external traffic when Ethernet is present. Bind a specific loopback address in a [socket application](../userspace/sockets.md#local-ipv4-addresses) to limit it to this guest.

### Broadcast and multicast

Try a multicast message on the loopback interface. These commands work with `zig build run -Dvirtio-net=false` too.

```sh
udp --listen --info --interface lo 239.1.2.3 43123 1 30000 &
netstat -g
udp --send --interface lo --ttl 7 239.1.2.3 43123 hello
wait
```

Wait for `239.1.2.3 on lo` in `netstat -g` before sending. The listener prints `ifindex=2 ttl=7` and the bytes `hello`. It stops after one packet or a 30-second timeout. The last two listener arguments are the packet count and the timeout in milliseconds per packet. The defaults are one packet and 2000 ms.

Select `eth0` or a local IPv4 address to change the multicast interface. A multicast TTL of zero keeps the packet local. `--no-loop` disables local delivery of outgoing multicast. To receive broadcasts, listen on `0.0.0.0`. Sending to `255.255.255.255` or the current subnet broadcast requires `udp --send --broadcast` and a DHCP lease. Each socket can join eight groups and queue four datagrams. See the [socket options](../userspace/sockets.md#broadcast-and-multicast) and [packet delivery rules](../subsystems/networking.md#ipv4-group-delivery).

Run `zig build test-groups` on the host to check Ethernet delivery. This boots a temporary guest, assigns `192.0.2.42/24` and exchanges broadcasts, multicast packets and IGMP queries with an [isolated peer](../../tools/qemu/group_link.zig). The test sends no traffic to the physical LAN.

### IPv6 addresses and datagrams

`netinfo -6` shows address state, the advertised route, DNS server if present, MTU, neighbor cache and traffic counters. `lo` has `::1` even without a NIC. With Ethernet, wait for `preferred` before using the link-local or advertised address. `ping -6` with no target probes the router.

```sh
netinfo -6
ping -6 ::1
ping -6
udp -6 --listen --info ff02::ca7e%lo 43126 1 10000 &
netstat -6
udp -6 --send --interface lo --ttl 7 --tos 9 ff02::ca7e 43126 hello
wait
```

The receiver prints the destination, interface, hop limit, traffic class, arrival time and `hello`. Use `%eth0` or `%1` for the first Ethernet zone and `%lo` or `%2` for local traffic. With `zig build run -Dvirtio-net=false`, omit the router probe. Both `musl-test --ipv6-race` and `dynamic-test --ipv6-multicast` work offline.

Run `zig build test-ipv6` on the host to verify [discovery and routing](../subsystems/networking.md#ipv6-discovery-and-routing) on a private Ethernet link. Pass `-Dvirtio-pci=true` to test PCI. [IPv6 sockets](../userspace/sockets.md#ipv6-datagram-sockets) have a separate port table. A datagram fits in one frame, up to 1452 payload bytes at MTU 1500.

### IPv6 streams and DNS

Use `-6` with `nslookup`, `ping`, `udp`, `tcp` and `httpget` to request [AAAA records](https://www.rfc-editor.org/rfc/rfc3596.html). `localhost` resolves to `::1` without a network device. Try a benchmark and a datagram exchange in the Cater shell. Wait for each server to print its listening address before sending.

```text
nslookup -6 localhost
echod -6 43127 3 &
netstat -6t
tcp -6 --bench localhost 43127 20577 3
wait
udpechod -6 43127 1 &
udp -6 --info ::1 43127 echo
wait
netstat -6t
```

The benchmark verifies 61,731 bytes. Each local stream uses two slots. `echod -6 --fork` runs a process per client. `muxd -6` serves TCP and UDP. To serve IPv4 and IPv6 together, use `muxd --dual` with a separate [listener](../userspace/sockets.md#ipv6-stream-sockets) for each family. Press `q` to drain active clients.

`nslookup [-6] name [server [port]]` accepts a numeric server in either family. With no explicit server, AAAA lookups prefer the router's advertised resolver and A lookups prefer DHCP. The other source is used when the preferred configuration is unavailable. A matching truncated response triggers a TCP retry to the same server and port.

Use `httpget -6 http://example.com/` for a name or `httpget http://[2001:db8::7]:8080/docs` for the [literal address syntax](https://www.rfc-editor.org/rfc/rfc3986.html#section-3.2.2). Replace the documentation address with a reachable server. The private `zig build test-ipv6` link supplies both DNS and HTTP without Internet access. It also tests inbound streams, bad checksums, retransmission and half-close.

### TCP transfers

Run `zig build tcp-echo` in a host terminal to start a concurrent echo server on `127.0.0.1:53538`. Boot Cater with `zig build run` in another terminal. In the guest, use [`tcp`](../../userspace/apps/network/tcp.zig) to send a pipe or file, then measure four simultaneous streams.

```sh
echo Cater | tcp 10.0.2.2 53538 -
tcp 10.0.2.2 53538 /etc/motd > /data/motd.txt
cat /data/motd.txt
tcp --bench 10.0.2.2 53538 262147 4
```

The first two transfers should print `Cater` and save the welcome message. With no input argument, `tcp <host> <port>` half-closes immediately and writes the response to stdout. Use `-` for standard input. After ten seconds without a ready descriptor the command reports a timeout.

`--bench` takes bytes per stream and an optional stream count from 1 to 16. It checks the echoed bytes on each connection and reports aggregate KiB/s in each direction, peak unacknowledged bytes on one connection and total retransmissions. Timing starts after all connections open and ends at the last EOF. [`netstat -t`](../userspace/native-abi.md#network-diagnostics) shows live TCP windows, reordering, RTT and loss counters. Stop the host server with Ctrl+C.

### TCP echo server

Start QEMU with `zig build run -Decho-port=53536` to forward `127.0.0.1:53536` on the host to guest TCP port 2222. Interactive runs disable forwarding by default.

Run `echod 2222 1` in the guest. Once it reports that it is listening, run this in a second host terminal.

```sh
python -c "import socket; s = socket.create_connection(('127.0.0.1', 53536)); s.sendall(b'Cater'); s.shutdown(socket.SHUT_WR); print(s.makefile('rb').read()); s.close()"
```

The client prints `b'Cater'` and the guest returns to the shell. [`echod`](../subsystems/networking.md#tcp-servers) defaults to port 2222. Omit the connection count to keep serving in the foreground. A single process uses [nonblocking sockets and `epoll`](../userspace/files.md#event-descriptors) to handle up to eight clients, each with a 30-second idle timeout. Run `echod --fork 2222 1` to try the same exchange with a child process.

### UDP client and server

Start QEMU with `zig build run -Dudp-port=53537`. Run `udpechod 2223 1` in Cater. Once it is listening, send a packet from another host terminal.

```sh
python -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3); s.sendto(b'Cater', ('127.0.0.1', 53537)); print(s.recv(1472)); s.close()"
```

The host prints `b'Cater'`. The server returns to the shell after one packet. Omit the count to keep listening. The forwarding rule binds only to host loopback and can be combined with `-Decho-port`.

To try the [UDP client](../userspace/sockets.md#ipv4-datagram-sockets), start this one-shot responder on the host.

```sh
python -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(('127.0.0.1', 53536)); data, peer = s.recvfrom(1472); s.sendto(data, peer); s.close()"
```

Run `udp 10.0.2.2 53536 Cater 2000` in the guest. The client accepts an IP address or hostname, a port, a message and an optional receive timeout in milliseconds. It writes the reply bytes directly to stdout. Both tools preserve datagrams up to 1472 bytes on IPv4 and 1452 bytes on IPv6 at MTU 1500. `netstat` shows each connected UDP peer and its drop count.

To inspect [packet metadata](../userspace/sockets.md#udp-control-messages), restart the host responder and run the following in Cater.

```sh
udp --info --ttl 48 --tos 16 10.0.2.2 53536 Cater > /tmp/reply
cat /tmp/reply
```

The command sets TTL and type of service on the outgoing packet. It prints the reply's local address, port, interface index, TTL, type of service, Unix arrival time and queue overflows to stderr. The file contains only the reply. Omit either send option to keep the socket default.

### Mixed TCP and UDP server

Start QEMU with both loopback forwards enabled.

```sh
zig build run -Decho-port=53536 -Dudp-port=53537
```

Run `muxd` in Cater. Try the [TCP](#tcp-echo-server) and [UDP](#udp-client-and-server) clients above against the same guest. The service listens on TCP 2222 and UDP 2223 and accepts up to eight streams. Each stream keeps its own pending output so a slow reader leaves the other clients free to make progress.

Press `q` in Cater or close the service's input pipe to stop accepting clients. Active streams can finish and close, with a 30-second idle limit. On exit, `muxd` reports connections, datagrams and [wait counters](../userspace/files.md#descriptor-flags-and-readiness). Use `muxd tcp-port udp-port` to select other guest ports. The built-in QEMU forwards always target 2222 and 2223.

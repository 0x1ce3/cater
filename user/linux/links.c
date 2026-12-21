/* Linux network interface acceptance. Only the multi-link modes depend
 * on the two private QEMU networks. All sockets close before returning. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <poll.h>
#include <pthread.h>
#include <sys/time.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef SO_BINDTOIFINDEX
#define SO_BINDTOIFINDEX 62
#endif
#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "links line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#define SA(addr) ((struct sockaddr *)&(addr))

static int open_socket(int family, int kind) {
    int fd = socket(family, kind | SOCK_CLOEXEC, 0);
    CHECK(fd >= 0);
    struct timeval wait = { .tv_sec = 4 };
    CHECK(!setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof wait));
    return fd;
}

static struct sockaddr_in address4(const char *ip, unsigned port) {
    struct sockaddr_in addr = { .sin_family = AF_INET, .sin_port = htons(port) };
    CHECK(inet_pton(AF_INET, ip, &addr.sin_addr) == 1);
    return addr;
}

static struct sockaddr_in6 address6(const char *ip, unsigned port, unsigned scope) {
    struct sockaddr_in6 addr = {
        .sin6_family = AF_INET6, .sin6_port = htons(port), .sin6_scope_id = scope,
    };
    CHECK(inet_pton(AF_INET6, ip, &addr.sin6_addr) == 1);
    return addr;
}

static int set_index(int fd, int index) {
    return setsockopt(fd, SOL_SOCKET, SO_BINDTOIFINDEX, &index, sizeof index);
}

static int get_index(int fd) {
    int index = -1;
    socklen_t len = sizeof index;
    CHECK(!getsockopt(fd, SOL_SOCKET, SO_BINDTOIFINDEX, &index, &len));
    CHECK(len == sizeof index);
    return index;
}

static void check_name(int fd, const char *name) {
    char buffer[IFNAMSIZ + 4];
    memset(buffer, 0xa5, sizeof buffer);
    socklen_t len = sizeof buffer;
    CHECK(!getsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, buffer, &len));
    if (name) {
        CHECK(len == strlen(name) + 1 && !strcmp(name, buffer));
    } else CHECK(!len);
    CHECK((unsigned char)buffer[len] == 0xa5);
}

static uint32_t get_ip(int fd, const char *name, int op) {
    struct ifreq r = {0};
    strcpy(r.ifr_name, name);
    CHECK(!ioctl(fd, op, &r));
    struct sockaddr_in addr;
    memcpy(&addr, &r.ifr_addr, sizeof addr);
    CHECK(addr.sin_family == AF_INET && addr.sin_port == 0);
    return ntohl(addr.sin_addr.s_addr);
}

static void check_device(int fd, const char *name, unsigned index) {
    struct ifreq r = {0};
    char text[IFNAMSIZ];
    strcpy(r.ifr_name, name);
    CHECK(!ioctl(fd, SIOCGIFINDEX, &r) && r.ifr_ifindex == (int)index);
    memset(r.ifr_name, 0xa5, IFNAMSIZ);
    CHECK(!ioctl(fd, SIOCGIFNAME, &r) && !strcmp(r.ifr_name, name));
    CHECK(if_nametoindex(name) == index);
    CHECK(if_indextoname(index, text) == text && !strcmp(text, name));
    CHECK(!ioctl(fd, SIOCGIFFLAGS, &r));
    CHECK((r.ifr_flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING));
    CHECK(r.ifr_flags & (index == 2 ? IFF_LOOPBACK : IFF_BROADCAST));
    CHECK(!ioctl(fd, SIOCGIFMTU, &r) && r.ifr_mtu == 1500);
    CHECK(!ioctl(fd, SIOCGIFHWADDR, &r));
    CHECK(r.ifr_hwaddr.sa_family == (index == 2 ? 772 : 1));
    if (index != 2) {
        const unsigned char *mac = (void *)r.ifr_hwaddr.sa_data;
        CHECK(mac[0] == 0x52 && mac[1] == 0x54 && mac[2] == 0);
        CHECK(mac[3] == 0xca && mac[4] == 0x7e && mac[5] == (index == 1 ? 0x15 : 0x16));
    }
}

static void inventory(int multiple) {
    _Static_assert(sizeof(struct ifreq) == 40 && sizeof(struct ifconf) == 16, "Linux netdevice layout");
    int fd = open_socket(AF_INET6, SOCK_DGRAM);
    check_device(fd, "lo", 2);
    CHECK(get_ip(fd, "lo", SIOCGIFADDR) == 0x7f000001);
    CHECK(get_ip(fd, "lo", SIOCGIFNETMASK) == 0xff000000);
    CHECK(get_ip(fd, "lo", SIOCGIFBRDADDR) == 0);
    struct ifreq entry = { .ifr_name = "invalid" };
    FAILS(ioctl(fd, SIOCGIFINDEX, &entry), ENODEV);
    entry.ifr_ifindex = 0;
    FAILS(ioctl(fd, SIOCGIFNAME, &entry), ENODEV);
    FAILS(ioctl(fd, SIOCGIFADDR, (void *)(uintptr_t)1), EFAULT);

    struct ifreq rows[5];
    struct ifconf sizes = {0};
    for (unsigned i = 0; i < 400; ++i) {
        CHECK(!ioctl(fd, SIOCGIFCONF, &sizes));
        if (!multiple || sizes.ifc_len == 3 * sizeof(entry)) break;
        usleep(10000);
    }
    CHECK(sizes.ifc_len >= (int)sizeof(entry) && sizes.ifc_len <= (int)sizeof rows);
    struct ifconf list = { .ifc_len = sizeof rows, .ifc_req = rows };
    CHECK(!ioctl(fd, SIOCGIFCONF, &list) && list.ifc_len == sizes.ifc_len);
    int found_lo = 0;
    for (int i = 0; i < list.ifc_len / (int)sizeof(entry); ++i)
        found_lo += !strcmp(rows[i].ifr_name, "lo");
    CHECK(found_lo == 1);
    memset(rows, 0xa5, sizeof rows);
    list.ifc_len = 2 * sizeof(entry) - 1;
    CHECK(!ioctl(fd, SIOCGIFCONF, &list) && list.ifc_len == sizeof(entry));
    CHECK((unsigned char)rows[1].ifr_name[0] == 0xa5);
    list.ifc_buf = (void *)(uintptr_t)1;
    FAILS(ioctl(fd, SIOCGIFCONF, &list), EFAULT);
    if (multiple) {
        CHECK(sizes.ifc_len == 3 * sizeof(entry));
        check_device(fd, "eth0", 1);
        check_device(fd, "eth1", 3);
        CHECK(get_ip(fd, "eth0", SIOCGIFADDR) == 0x0a00020f);
        CHECK(get_ip(fd, "eth1", SIOCGIFADDR) == 0x0a2a012a);
        CHECK(get_ip(fd, "eth1", SIOCGIFNETMASK) == 0xffff0000);
        CHECK(get_ip(fd, "eth1", SIOCGIFBRDADDR) == 0x0a2affff);
    }
    CHECK(!close(fd));
}

int test_links_inventory(void) {
    inventory(1);
    puts("links inventory passed");
    return 0;
}

static void options(int family, int type) {
    int fd = open_socket(family, type);
    int alias = dup(fd);
    CHECK(alias >= 0 && get_index(fd) == 0);
    check_name(fd, NULL);
    CHECK(!setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, "lo", 2));
    CHECK(get_index(alias) == 2);
    check_name(alias, "lo");
    char small[IFNAMSIZ - 1];
    socklen_t len = sizeof small;
    FAILS(getsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, small, &len), EINVAL);
    FAILS(set_index(alias, -1), EINVAL);
    FAILS(set_index(alias, 55), ENODEV);
    FAILS(setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, "eth22", 6), ENODEV);
    FAILS(setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, (void *)(uintptr_t)1, 2), EFAULT);
    FAILS(setsockopt(fd, SOL_SOCKET, SO_BINDTOIFINDEX, small, 1), EINVAL);
    CHECK(get_index(fd) == 2);
    CHECK(!set_index(alias, 0));
    check_name(fd, NULL);
    CHECK(!set_index(fd, 2));
    CHECK(!setsockopt(alias, SOL_SOCKET, SO_BINDTODEVICE, NULL, 0));
    CHECK(get_index(fd) == 0);
    CHECK(!set_index(fd, 2));
    if (family == AF_INET) {
        struct sockaddr_in local = address4("127.0.0.1", 0);
        CHECK(!bind(fd, SA(local), sizeof local));
    } else {
        struct sockaddr_in6 local = address6("::1", 0, 0);
        CHECK(!bind(fd, SA(local), sizeof local));
    }
    FAILS(set_index(alias, 0), EINVAL);
    CHECK(!set_index(alias, 2));
    CHECK(!close(fd) && get_index(alias) == 2);
    CHECK(!close(alias));
}

int test_links_options(void) {
    inventory(0);
    options(AF_INET, SOCK_DGRAM);
    options(AF_INET6, SOCK_DGRAM);
    options(AF_INET, SOCK_STREAM);
    options(AF_INET6, SOCK_STREAM);
    puts("links options passed");
    return 0;
}

static size_t read_report(int fd, char output[2049], size_t start) {
    size_t used = start;
    for (;;) {
        ssize_t amount = read(fd, output + used, 2049 - used);
        CHECK(amount >= 0);
        if (!amount) break;
        used += amount;
        CHECK(used <= 2048);
    }
    output[used] = 0;
    return used;
}

static void contains(const char *path, const char *match) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    char text[2049];
    CHECK(fd >= 0 && read_report(fd, text, 0) && strstr(text, match));
    CHECK(!close(fd));
}

static void loop_packet(int family) {
    int fd = open_socket(family, SOCK_DGRAM);
    CHECK(!set_index(fd, 2));
    struct sockaddr_storage local = {0};
    socklen_t len;
    if (family == AF_INET) {
        struct sockaddr_in a = address4("127.0.0.1", 0);
        len = sizeof a;
        memcpy(&local, &a, len);
    } else {
        struct sockaddr_in6 a = address6("::1", 0, 0);
        len = sizeof a;
        memcpy(&local, &a, len);
    }
    CHECK(!bind(fd, SA(local), len) && !getsockname(fd, SA(local), &len));
    CHECK(sendto(fd, "abc", 3, 0, SA(local), len) == 3);
    char message[4];
    CHECK(read(fd, message, sizeof message) == 3 && !memcmp(message, "abc", 3));
    CHECK(!close(fd));
}

static void loop_counters(char *text, unsigned long long *bytes, unsigned long long *packets) {
    char *line = strstr(text, "lo:");
    unsigned long long sent, count;
    CHECK(line && sscanf(line, "lo: %llu %llu 0 0 0 0 0 0 %llu %llu", bytes, packets, &sent, &count) == 4);
    CHECK(sent == *bytes && count == *packets);
}

int test_links_records(void) {
    char before[2049], after[2049];
    unsigned long long rx1, rx2, packets1, packets2;
    int fd = open("/proc/net/dev", O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0 && read(fd, before, 7) == 7);
    loop_packet(AF_INET);
    loop_packet(AF_INET6);
    size_t len = read_report(fd, before, 7);
    CHECK(!memcmp(before, "Inter-|", 7));
    CHECK(!lseek(fd, 0, SEEK_SET) && read_report(fd, after, 0) == len);
    CHECK(!memcmp(before, after, len) && !close(fd));
    fd = open("/proc/self/net/dev", O_RDONLY);
    CHECK(fd >= 0 && read_report(fd, after, 0) && !close(fd));
    loop_counters(before, &rx1, &packets1);
    loop_counters(after, &rx2, &packets2);
    CHECK(rx2 == rx1 + (28 + 3) + (48 + 3) && packets2 == packets1 + 2);
    CHECK((strstr(after, "eth0:") != NULL) == (if_nametoindex("eth0") != 0));
    contains("/proc/thread-self/net/if_inet6", "00000000000000000000000000000001 02 80 10 80");
    contains("/proc/net/ipv6_route", "00000000000000000000000000000001 80 ");
    contains("/proc/net/arp", "HW address");
    contains("/proc/self/net/route", "lo\t0000007F\t00000000\t0001");
    if (if_nametoindex("eth1")) {
        contains("/proc/net/dev", "eth1:");
        contains("/proc/net/route", "eth1\t00002A0A");
        contains("/proc/net/route", "eth1\t00000000\t02002A0A\t0003");
        contains("/proc/self/net/if_inet6", "fec1000000000000505400fffeca7e16 03 40 00 00");
        contains("/proc/net/ipv6_route", "fec10000000000000000000000000000 40 ");
    }
    puts("links records passed");
    return 0;
}

static void shared_port(int family, int type) {
    int a = open_socket(family, type);
    int b = open_socket(family, type);
    int any = open_socket(family, type);
    CHECK(!setsockopt(a, SOL_SOCKET, SO_BINDTODEVICE, "eth0", 5));
    CHECK(!set_index(b, 3));
    check_name(a, "eth0");
    check_name(b, "eth1");
    const unsigned port = type == SOCK_DGRAM ? 42251 : 42252;
    struct sockaddr_in v4 = address4("0.0.0.0", port);
    struct sockaddr_in6 v6 = address6("::", port, 0);
    struct sockaddr *local = family == AF_INET ? SA(v4) : SA(v6);
    socklen_t len = family == AF_INET ? sizeof v4 : sizeof v6;
    CHECK(!bind(a, local, len) && !bind(b, local, len));
    FAILS(bind(any, local, len), EADDRINUSE);
    CHECK(!set_index(any, 1));
    FAILS(bind(any, local, len), EADDRINUSE);
    if (type == SOCK_STREAM) CHECK(!listen(a, 4) && !listen(b, 4));
    CHECK(!close(a) && !close(b) && !close(any));
}

int test_links_binding(void) {
    shared_port(AF_INET, SOCK_DGRAM);
    shared_port(AF_INET, SOCK_STREAM);
    shared_port(AF_INET6, SOCK_DGRAM);
    shared_port(AF_INET6, SOCK_STREAM);
    puts("links binding passed");
    return 0;
}

static uint32_t local4(int fd) {
    struct sockaddr_in local;
    socklen_t len = sizeof local;
    CHECK(!getsockname(fd, SA(local), &len));
    CHECK(len == sizeof local && local.sin_family == AF_INET && local.sin_port);
    return ntohl(local.sin_addr.s_addr);
}

static void route4(const char *address, int index, uint32_t expected) {
    int fd = open_socket(AF_INET, SOCK_DGRAM);
    struct sockaddr_in peer = address4(address, 53535);
    CHECK(!set_index(fd, index));
    CHECK(!connect(fd, SA(peer), sizeof peer));
    CHECK(local4(fd) == expected && get_index(fd) == index);
    CHECK(!close(fd));
}

static void route6(const char *address, int index, const char *expected) {
    int fd = open_socket(AF_INET6, SOCK_DGRAM);
    struct sockaddr_in6 peer = address6(address, 53535, 0);
    struct sockaddr_in6 source = address6(expected, 0, 0);
    CHECK(!set_index(fd, index));
    CHECK(!connect(fd, SA(peer), sizeof peer));
    struct sockaddr_in6 local;
    socklen_t len = sizeof local;
    CHECK(!getsockname(fd, SA(local), &len));
    CHECK(len == sizeof local && local.sin6_family == AF_INET6 && local.sin6_port);
    CHECK(!memcmp(&source.sin6_addr, &local.sin6_addr, sizeof local.sin6_addr));
    CHECK(local.sin6_scope_id == (IN6_IS_ADDR_LINKLOCAL(&local.sin6_addr) ? (unsigned)index : 0));
    CHECK(!close(fd));
}

int test_links_routing(void) {
    route4("10.0.2.2", 0, 0x0a00020f);
    route4("10.42.0.2", 0, 0x0a2a012a);
    route4("192.0.2.99", 0, 0x0a00020f);
    route4("192.0.2.99", 3, 0x0a2a012a);
    route4("10.0.2.2", 3, 0x0a2a012a);
    int fd = open_socket(AF_INET, SOCK_DGRAM);
    struct sockaddr_in first = address4("10.0.2.15", 0);
    struct sockaddr_in second = address4("10.42.1.42", 0);
    CHECK(!set_index(fd, 3));
    FAILS(bind(fd, SA(first), sizeof first), EADDRNOTAVAIL);
    CHECK(!bind(fd, SA(second), sizeof second));
    CHECK(!close(fd));

    /* Wait for DAD on both global addresses before testing source selection. */
    for (int i = 0; i < 2; ++i) {
        struct sockaddr_in6 local = address6(i ? "fec1::5054:ff:feca:7e16" : "fec0::5054:ff:feca:7e15", 0, 0);
        fd = open_socket(AF_INET6, SOCK_DGRAM);
        for (int j = 0; bind(fd, SA(local), sizeof local); ++j) {
            CHECK(errno == EADDRNOTAVAIL && j < 500);
            usleep(10000);
        }
        CHECK(!close(fd));
    }
    route6("fec0::2", 0, "fec0::5054:ff:feca:7e15");
    route6("fec1::2", 0, "fec1::5054:ff:feca:7e16");
    route6("2001:db8:feed::1", 3, "fec1::5054:ff:feca:7e16");
    route6("fe80::2", 3, "fe80::5054:ff:feca:7e16");
    struct sockaddr_in6 peer = address6("fe80::2", 53535, 1);
    fd = open_socket(AF_INET6, SOCK_DGRAM);
    CHECK(!set_index(fd, 3));
    FAILS(connect(fd, SA(peer), sizeof peer), EINVAL);
    peer.sin6_scope_id = 3;
    CHECK(!connect(fd, SA(peer), sizeof peer));
    CHECK(!close(fd));
    puts("links routing passed");
    return 0;
}

static void isolate_udp(int i) {
    const char *local_ip[] = {"10.0.2.15", "10.42.1.42"};
    int sockets[2] = {open_socket(AF_INET, SOCK_DGRAM), open_socket(AF_INET, SOCK_DGRAM)};
    int tx = open_socket(AF_INET, SOCK_DGRAM);
    int indexes[2] = {1, 3};
    struct sockaddr_in any = address4("0.0.0.0", 42255);
    for (int k = 0; k < 2; ++k) {
        CHECK(!set_index(sockets[k], indexes[k]));
        CHECK(!bind(sockets[k], SA(any), sizeof any));
    }
    struct sockaddr_in target = address4(local_ip[i], 42255);
    CHECK(sendto(tx, "bound", 5, 0, SA(target), sizeof target) == 5);
    char buf[16];
    CHECK(recv(sockets[i], buf, sizeof buf, 0) == 5 && !memcmp(buf, "bound", 5));
    FAILS(recv(sockets[1-i], buf, sizeof buf, MSG_DONTWAIT), EAGAIN);
    CHECK(!close(tx) && !close(sockets[0]) && !close(sockets[1]));
}

static void isolate_tcp(int i) {
    int servers[2] = {open_socket(AF_INET6, SOCK_STREAM), open_socket(AF_INET6, SOCK_STREAM)};
    int tx = open_socket(AF_INET6, SOCK_STREAM);
    int indexes[2] = {1, 3};
    struct sockaddr_in6 any = address6("::", 42256, 0);
    for (int k = 0; k < 2; ++k) {
        CHECK(!set_index(servers[k], indexes[k]));
        CHECK(!bind(servers[k], SA(any), sizeof any));
        CHECK(!listen(servers[k], 2));
    }
    const char *names[] = {"fe80::5054:ff:feca:7e15", "fe80::5054:ff:feca:7e16"};
    struct sockaddr_in6 peer = address6(names[i], 42256, 0);
    CHECK(!set_index(tx, indexes[i]));
    CHECK(!connect(tx, SA(peer), sizeof peer));
    socklen_t len = sizeof peer;
    int child = accept(servers[i], SA(peer), &len);
    CHECK(child >= 0 && peer.sin6_scope_id == (unsigned)indexes[i]);
    CHECK(get_index(child) == indexes[i]);
    CHECK(!getpeername(tx, SA(peer), &len) && peer.sin6_scope_id == (unsigned)indexes[i]);
    struct pollfd other = { .fd = servers[1-i], .events = POLLIN };
    CHECK(poll(&other, 1, 0) == 0);
    CHECK(write(tx, "tcp", 3) == 3);
    char buf[16];
    CHECK(read(child, buf, sizeof buf) == 3 && !memcmp(buf, "tcp", 3));
    CHECK(!close(tx) && !close(child) && !close(servers[0]) && !close(servers[1]));
}

static void group_test(int family) {
    int fds[2] = {open_socket(family, SOCK_DGRAM), open_socket(family, SOCK_DGRAM)};
    int tx = open_socket(family, SOCK_DGRAM);
    int indexes[2] = {1, 3};
    const int enabled = 1, disabled = 0;
    struct sockaddr_in any = address4("0.0.0.0", 42257);
    struct sockaddr_in6 any6 = address6("::", 42257, 0);
    struct sockaddr_in dst = address4("239.42.0.7", 42257);
    struct sockaddr_in6 dst6 = address6("ff02::422", 42257, 3);
    for (int k = 0; k < 2; ++k) {
        int fd = fds[k];
        CHECK(!setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof enabled));
        if (family == AF_INET) {
            struct ip_mreqn join = { .imr_multiaddr = dst.sin_addr, .imr_ifindex = indexes[k] };
            CHECK(!setsockopt(fd, IPPROTO_IP, IP_MULTICAST_ALL, &disabled, sizeof disabled));
            CHECK(!setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &join, sizeof join));
            CHECK(!bind(fd, SA(any), sizeof any));
        } else {
            struct ipv6_mreq join = { .ipv6mr_multiaddr = dst6.sin6_addr, .ipv6mr_interface = indexes[k] };
            CHECK(!setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_ALL, &disabled, sizeof disabled));
            CHECK(!setsockopt(fd, IPPROTO_IPV6, IPV6_JOIN_GROUP, &join, sizeof join));
            CHECK(!bind(fd, SA(any6), sizeof any6));
        }
    }
    CHECK(!set_index(tx, 3));
    if (family == AF_INET) CHECK(sendto(tx, "mc", 2, 0, SA(dst), sizeof dst) == 2);
    else CHECK(sendto(tx, "mc", 2, 0, SA(dst6), sizeof dst6) == 2);
    char bytes[8];
    CHECK(recv(fds[1], bytes, sizeof bytes, 0) == 2 && !memcmp(bytes, "mc", 2));
    FAILS(recv(fds[0], bytes, sizeof bytes, MSG_DONTWAIT), EAGAIN);
    CHECK(!close(tx) && !close(fds[0]) && !close(fds[1]));
}

/* A local request to a NIC address must carry a usable selector for
 * sendmsg, including the original scope on link-local IPv6 replies. */
static void reply_on_link(int family, const char *ip, unsigned index, unsigned scope) {
    int rx = open_socket(family, SOCK_DGRAM), tx = open_socket(family, SOCK_DGRAM);
    const int yes = 1;
    CHECK(!set_index(rx, index) && !set_index(tx, index));
    if (family == AF_INET) {
        struct sockaddr_in any = address4("0.0.0.0", 42257), dest = address4(ip, 42257);
        CHECK(!setsockopt(rx, IPPROTO_IP, IP_PKTINFO, &yes, sizeof yes));
        CHECK(!bind(rx, SA(any), sizeof any) && !connect(tx, SA(dest), sizeof dest));
    } else {
        struct sockaddr_in6 any = address6("::", 42257, 0), dest = address6(ip, 42257, scope);
        CHECK(!setsockopt(rx, IPPROTO_IPV6, IPV6_RECVPKTINFO, &yes, sizeof yes));
        CHECK(!bind(rx, SA(any), sizeof any) && !connect(tx, SA(dest), sizeof dest));
    }
    CHECK(send(tx, "reply", 5, 0) == 5);
    union { struct cmsghdr align; char bytes[64]; } control;
    char data[5];
    struct iovec vector = { .iov_base = data, .iov_len = sizeof data };
    struct sockaddr_storage from;
    struct msghdr msg = {
        .msg_name = &from, .msg_namelen = sizeof from, .msg_iov = &vector,
        .msg_iovlen = 1, .msg_control = control.bytes, .msg_controllen = sizeof control,
    };
    CHECK(recvmsg(rx, &msg, 0) == 5 && !msg.msg_flags);
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    CHECK(header && msg.msg_controllen == CMSG_ALIGN(header->cmsg_len));
    if (family == AF_INET) {
        struct in_pktinfo info;
        CHECK(header->cmsg_type == IP_PKTINFO && header->cmsg_len == CMSG_LEN(sizeof info));
        memcpy(&info, CMSG_DATA(header), sizeof info);
        CHECK((unsigned)info.ipi_ifindex == index && info.ipi_spec_dst.s_addr == inet_addr(ip));
    } else {
        struct in6_pktinfo info;
        CHECK(header->cmsg_type == IPV6_PKTINFO && header->cmsg_len == CMSG_LEN(sizeof info));
        memcpy(&info, CMSG_DATA(header), sizeof info);
        CHECK(info.ipi6_ifindex == index && ((struct sockaddr_in6 *)&from)->sin6_scope_id == scope);
    }
    CHECK(sendmsg(rx, &msg, 0) == 5);
    memset(data, 0, sizeof data);
    CHECK(recv(tx, data, sizeof data, 0) == 5 && !memcmp(data, "reply", 5));
    CHECK(!close(tx) && !close(rx));
}

int test_links_isolation(void) {
    reply_on_link(AF_INET, "10.0.2.15", 1, 0);
    reply_on_link(AF_INET, "10.42.1.42", 3, 0);
    reply_on_link(AF_INET6, "fec1::5054:ff:feca:7e16", 3, 0);
    reply_on_link(AF_INET6, "fe80::5054:ff:feca:7e16", 3, 3);
    isolate_udp(0);
    isolate_udp(1);
    isolate_tcp(0);
    isolate_tcp(1);
    group_test(AF_INET);
    group_test(AF_INET6);
    puts("links isolation passed");
    return 0;
}

static void exchange_udp(int i, struct sockaddr_in peer) {
    int fd = open_socket(AF_INET, SOCK_DGRAM);
    const int enabled = 1, index = i ? 3 : 1;
    const uint32_t expected = i ? 0x0a2a012a : 0x0a00020f;
    CHECK(!setsockopt(fd, IPPROTO_IP, IP_PKTINFO, &enabled, sizeof enabled));
    struct sockaddr_in any = address4("0.0.0.0", 42259);
    CHECK(!set_index(fd, index));
    CHECK(!bind(fd, SA(any), sizeof any));
    CHECK(!connect(fd, SA(peer), sizeof peer) && local4(fd) == expected);
    for (unsigned round = 0; round < 10; ++round) {
        unsigned char payload[] = {0xc2, i, round, i + round};
        struct iovec iov = { .iov_base = payload, .iov_len = sizeof payload };
        union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(struct in_pktinfo))]; } control = {0};
        struct msghdr msg = {
            .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.bytes, .msg_controllen = sizeof control.bytes,
        };
        struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
        header->cmsg_level = IPPROTO_IP;
        header->cmsg_type = IP_PKTINFO;
        header->cmsg_len = CMSG_LEN(sizeof(struct in_pktinfo));
        struct in_pktinfo selected = { .ipi_ifindex = index, .ipi_spec_dst.s_addr = htonl(expected) };
        if (!round) {
            struct in_pktinfo wrong = { .ipi_ifindex = i ? 1 : 3 };
            memcpy(CMSG_DATA(header), &wrong, sizeof wrong);
            FAILS(sendmsg(fd, &msg, 0), EINVAL);
        }
        memcpy(CMSG_DATA(header), &selected, sizeof selected);
        CHECK(sendmsg(fd, &msg, 0) == (ssize_t)sizeof payload);
        unsigned char reply[sizeof payload];
        iov.iov_base = reply;
        memset(&control, 0, sizeof control);
        CHECK(recvmsg(fd, &msg, 0) == (ssize_t)sizeof reply);
        CHECK(!memcmp(reply, payload, sizeof payload) && !(msg.msg_flags & MSG_CTRUNC));
        header = CMSG_FIRSTHDR(&msg);
        CHECK(header && header->cmsg_level == IPPROTO_IP && header->cmsg_type == IP_PKTINFO);
        struct in_pktinfo actual;
        memcpy(&actual, CMSG_DATA(header), sizeof actual);
        CHECK(actual.ipi_ifindex == index && ntohl(actual.ipi_addr.s_addr) == expected);
    }
    CHECK(!close(fd));
}

static void exchange_tcp(int i, struct sockaddr_in peer) {
    int fd = open_socket(AF_INET, SOCK_STREAM);
    int index = i ? 3 : 1;
    CHECK(!set_index(fd, index));
    CHECK(!connect(fd, SA(peer), sizeof peer));
    CHECK(local4(fd) == (i ? 0x0a2a012a : 0x0a00020f));
    unsigned char payload[3001], reply[sizeof payload];
    for (unsigned j = 0; j < sizeof payload; ++j) payload[j] = (j ^ (29 * i)) & 255;
    for (int round = 0; round < 8; ++round) {
        payload[0] = round;
        for (size_t at = 0; at < sizeof payload;) {
            ssize_t n = write(fd, payload + at, sizeof payload - at);
            CHECK(n > 0);
            at += n;
        }
        for (size_t at = 0; at < sizeof reply;) {
            ssize_t n = read(fd, reply + at, sizeof reply - at);
            CHECK(n > 0);
            at += n;
        }
        CHECK(!memcmp(payload, reply, sizeof reply));
    }
    CHECK(!shutdown(fd, SHUT_WR) && read(fd, reply, 1) == 0);
    CHECK(!close(fd));
}

static void *worker(void *arg) {
    int task = (int)(uintptr_t)arg;
    int i = task & 1;
    struct sockaddr_in peer = address4(i ? "10.42.0.2" : "10.0.2.2", 53535);
    if (task < 2) exchange_udp(i, peer);
    else exchange_tcp(i, peer);
    return NULL;
}

int test_links_parallel(void) {
    pthread_t jobs[4];
    for (uintptr_t i = 0; i < 4; ++i) CHECK(!pthread_create(&jobs[i], NULL, worker, (void *)i));
    for (int i = 0; i < 4; ++i) CHECK(!pthread_join(jobs[i], NULL));
    puts("links parallel passed");
    return 0;
}

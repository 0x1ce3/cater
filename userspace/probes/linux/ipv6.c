/* Linux IPv6 socket acceptance. Each case owns its ports and descriptors. The
 * ordinary suites use only local routes and work without Ethernet. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>
#include "cmsg_helpers.h"

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "IPv6 line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#define SA(addr) ((struct sockaddr *)&(addr))

static struct sockaddr_in6 address(const char *literal, unsigned port, unsigned scope) {
    struct sockaddr_in6 result = {
        .sin6_family = AF_INET6, .sin6_port = htons(port), .sin6_scope_id = scope,
    };
    CHECK(inet_pton(AF_INET6, literal, &result.sin6_addr) == 1);
    return result;
}

static int open6(void) {
    int fd = socket(AF_INET6, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP);
    CHECK(fd >= 0);
    struct timeval wait = { .tv_sec = 3 };
    CHECK(!setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof wait));
    return fd;
}

static int get(int fd, int level, int name) {
    int value = -1;
    socklen_t len = sizeof value;
    CHECK(!getsockopt(fd, level, name, &value, &len) && len == sizeof value);
    return value;
}

static void set(int fd, int level, int name, int value) {
    CHECK(!setsockopt(fd, level, name, &value, sizeof value));
    CHECK(get(fd, level, name) == value);
}

static struct sockaddr_in6 endpoint(int fd, int peer) {
    struct sockaddr_in6 addr;
    memset(&addr, 0xff, sizeof addr);
    socklen_t len = sizeof addr;
    int result = peer ? getpeername(fd, SA(addr), &len) : getsockname(fd, SA(addr), &len);
    CHECK(!result && len == sizeof addr && addr.sin6_family == AF_INET6 && !addr.sin6_flowinfo);
    return addr;
}

static struct sockaddr_in6 assign(int fd, struct sockaddr_in6 addr) {
    CHECK(bind(fd, SA(addr), sizeof addr) == 0);
    struct sockaddr_in6 local = endpoint(fd, 0);
    CHECK(IN6_ARE_ADDR_EQUAL(&local.sin6_addr, &addr.sin6_addr) && local.sin6_port);
    CHECK(!addr.sin6_port || addr.sin6_port == local.sin6_port);
    return local;
}

static void transmit(int fd, struct sockaddr_in6 dest, const void *bytes, size_t len) {
    CHECK(sendto(fd, bytes, len, 0, SA(dest), sizeof dest) == (ssize_t)len);
}

static void empty(int fd) {
    char byte;
    FAILS(recv(fd, &byte, 1, MSG_DONTWAIT), EAGAIN);
}

int test_ipv6_names(void) {
    _Static_assert(sizeof(struct sockaddr_in6) == 28, "Linux sockaddr_in6");
    _Static_assert(sizeof(struct in6_pktinfo) == 20, "Linux in6_pktinfo");
    _Static_assert(sizeof(struct ipv6_mreq) == 20, "Linux ipv6_mreq");
    int a = open6(), b = open6();
    CHECK(get(a, SOL_SOCKET, SO_DOMAIN) == AF_INET6);
    CHECK(get(a, SOL_SOCKET, SO_TYPE) == SOCK_DGRAM);
    CHECK(get(a, SOL_SOCKET, SO_PROTOCOL) == IPPROTO_UDP);
    CHECK(get(a, IPPROTO_IPV6, IPV6_V6ONLY) == 1);
    CHECK(fcntl(a, F_GETFD) == FD_CLOEXEC);
    struct sockaddr_in6 local = endpoint(a, 0);
    CHECK(IN6_IS_ADDR_UNSPECIFIED(&local.sin6_addr) && !local.sin6_port);
    socklen_t len = sizeof local;
    FAILS(getpeername(a, SA(local), &len), ENOTCONN);
    struct sockaddr_in6 wrong = address("2001:db8::bad", 40007, 0);
    FAILS(bind(a, SA(wrong), sizeof wrong), EADDRNOTAVAIL);
    wrong = address("fe80::1", 40007, 0);
    FAILS(bind(a, SA(wrong), sizeof wrong), EINVAL);
    wrong.sin6_scope_id = 999;
    FAILS(connect(a, SA(wrong), sizeof wrong), ENODEV);
    wrong = address("::ffff:127.0.0.1", 40007, 0);
    FAILS(connect(a, SA(wrong), sizeof wrong), EAFNOSUPPORT);
    wrong.sin6_family = AF_INET;
    FAILS(bind(a, SA(wrong), sizeof wrong), EAFNOSUPPORT);
    FAILS(bind(a, (void *)(uintptr_t)1, sizeof wrong), EFAULT);
    local = address("::1", 40007, 0);
    FAILS(bind(a, SA(local), 23), EINVAL);
    CHECK(!bind(a, SA(local), 24));
    FAILS(bind(a, SA(local), sizeof local), EINVAL);
    struct sockaddr_in6 any = address("::", 40007, 0);
    FAILS(bind(b, SA(any), sizeof any), EADDRINUSE);
    int v4 = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in other = { .sin_family = AF_INET, .sin_port = local.sin6_port };
    CHECK(v4 >= 0 && !bind(v4, SA(other), sizeof other));
    CHECK(!connect(b, SA(local), sizeof local));
    struct sockaddr_in6 name = endpoint(b, 0);
    CHECK(IN6_IS_ADDR_LOOPBACK(&name.sin6_addr) && !name.sin6_scope_id && name.sin6_port);
    struct sockaddr_in6 peer = endpoint(b, 1);
    CHECK(!memcmp(&local, &peer, sizeof local));
    CHECK(get(b, IPPROTO_IPV6, IPV6_MTU) == 1500);
    unsigned char prefix[5];
    memset(prefix, 0x5a, sizeof prefix);
    len = 4;
    CHECK(!getpeername(b, (struct sockaddr *)prefix, &len) && len == sizeof peer);
    CHECK(!memcmp(prefix, &peer, 4) && prefix[4] == 0x5a);
    struct sockaddr unspec = { .sa_family = AF_UNSPEC };
    CHECK(!connect(b, &unspec, 2));
    peer = endpoint(b, 0);
    CHECK(IN6_IS_ADDR_UNSPECIFIED(&peer.sin6_addr) && peer.sin6_port == name.sin6_port);
    FAILS(send(b, "x", 1, 0), EDESTADDRREQ);
    CHECK(!close(v4) && !close(a) && !close(b));
    puts("ipv6 names passed");
    return 0;
}

int test_ipv6_udp(void) {
    int a = open6(), b = open6(), other = open6();
    struct sockaddr_in6 dest = assign(a, address("::1", 0, 0));
    CHECK(!connect(b, SA(dest), sizeof dest));
    struct sockaddr_in6 sender = endpoint(b, 0);
    CHECK(!connect(a, SA(sender), sizeof sender));
    transmit(other, dest, "filtered", 8);
    empty(a);
    char data[1453], result[sizeof data];
    for (size_t i = 0; i < sizeof data; ++i) data[i] = (char)(i * 37 + 11);
    FAILS(write(b, data, sizeof data), EMSGSIZE);
    CHECK(write(b, data, 1452) == 1452);
    CHECK(recv(a, result, 5, MSG_PEEK | MSG_TRUNC) == 1452 && !memcmp(data, result, 5));
    socklen_t len = sizeof sender;
    FAILS(recvfrom(a, result, 128, 0, (void *)(uintptr_t)1, &len), EFAULT);
    memset(&sender, 0, sizeof sender);
    CHECK(recvfrom(a, result, sizeof result, 0, SA(sender), &len) == 1452);
    CHECK(!memcmp(data, result, 1452) && len == sizeof sender && sender.sin6_port == endpoint(b, 0).sin6_port);
    CHECK(send(b, "", 0, 0) == 0);
    struct pollfd poller = { a, POLLIN, 0 };
    CHECK(poll(&poller, 1, 200) == 1 && (poller.revents & POLLIN));
    CHECK(read(a, result, 1) == 0);
    empty(a);
    int copy = dup(b);
    CHECK(copy >= 0 && !close(b));
    CHECK(write(copy, "ping", 4) == 4 && read(a, result, sizeof result) == 4 && !memcmp(result, "ping", 4));
    CHECK(write(a, "pong", 4) == 4 && read(copy, result, sizeof result) == 4 && !memcmp(result, "pong", 4));
    CHECK(!close(a));
    CHECK(write(copy, "lost", 4) == 4);
    len = sizeof(int);
    FAILS(getsockopt(copy, SOL_SOCKET, SO_ERROR, (void *)(uintptr_t)1, &len), EFAULT);
    CHECK(get(copy, SOL_SOCKET, SO_ERROR) == ECONNREFUSED && !get(copy, SOL_SOCKET, SO_ERROR));
    CHECK(write(copy, "lost", 4) == 4);
    FAILS(recv(copy, result, sizeof result, 0), ECONNREFUSED);
    CHECK(!shutdown(copy, SHUT_RDWR));
    CHECK(recv(copy, result, sizeof result, 0) == 0);
    FAILS(send(copy, "x", 1, MSG_NOSIGNAL), EPIPE);
    CHECK(!close(copy) && !close(other));
    puts("ipv6 udp passed");
    return 0;
}

static void enable_info(int fd) {
    set(fd, IPPROTO_IPV6, IPV6_RECVPKTINFO, 1);
    set(fd, IPPROTO_IPV6, IPV6_RECVHOPLIMIT, 1);
    set(fd, IPPROTO_IPV6, IPV6_RECVTCLASS, 1);
    set(fd, IPPROTO_IPV6, IPV6_RECVORIGDSTADDR, 1);
    set(fd, SOL_SOCKET, SO_TIMESTAMPNS, 1);
    set(fd, SOL_SOCKET, SO_RXQ_OVFL, 1);
}

union ancillary {
    struct cmsghdr header;
    unsigned char bytes[240];
};

static void check_info(int fd, struct sockaddr_in6 dest, unsigned index, int hops, int traffic,
        const char *expected, int overflow, const struct sockaddr_in6 *from) {
    char data[128];
    struct iovec vec = { data, sizeof data };
    union ancillary control;
    struct sockaddr_in6 source;
    struct msghdr msg = {
        .msg_name = &source, .msg_namelen = sizeof source, .msg_iov = &vec, .msg_iovlen = 1,
        .msg_control = &control, .msg_controllen = sizeof control,
    };
    ssize_t n = recvmsg(fd, &msg, 0);
    CHECK(n == (ssize_t)strlen(expected) && !memcmp(expected, data, n) && !msg.msg_flags);
    CHECK(msg.msg_namelen == sizeof source && source.sin6_family == AF_INET6 && source.sin6_port);
    if (from) CHECK(!memcmp(from, &source, sizeof source));
    unsigned seen = 0;
    for (struct cmsghdr *h = CMSG_FIRSTHDR(&msg); h; h = next_header(&msg, h)) {
        if (h->cmsg_level == SOL_SOCKET) {
            if (h->cmsg_type == SCM_TIMESTAMPNS) {
                struct timespec stamp;
                CHECK(h->cmsg_len == CMSG_LEN(sizeof stamp));
                memcpy(&stamp, CMSG_DATA(h), sizeof stamp);
                CHECK(stamp.tv_sec >= 0 && stamp.tv_nsec >= 0 && stamp.tv_nsec < 1000000000);
                seen |= 1;
            } else {
                int value;
                CHECK(h->cmsg_type == SO_RXQ_OVFL && h->cmsg_len == CMSG_LEN(sizeof value));
                memcpy(&value, CMSG_DATA(h), sizeof value);
                CHECK(value == overflow);
                seen |= 2;
            }
            continue;
        }
        CHECK(h->cmsg_level == IPPROTO_IPV6);
        if (h->cmsg_type == IPV6_PKTINFO) {
            struct in6_pktinfo info;
            CHECK(h->cmsg_len == CMSG_LEN(sizeof info));
            memcpy(&info, CMSG_DATA(h), sizeof info);
            CHECK(info.ipi6_ifindex == index && IN6_ARE_ADDR_EQUAL(&info.ipi6_addr, &dest.sin6_addr));
            seen |= 4;
        } else if (h->cmsg_type == IPV6_ORIGDSTADDR) {
            CHECK(h->cmsg_len == CMSG_LEN(sizeof dest) && !memcmp(CMSG_DATA(h), &dest, sizeof dest));
            seen |= 8;
        } else {
            int value;
            CHECK(h->cmsg_len == CMSG_LEN(sizeof value));
            memcpy(&value, CMSG_DATA(h), sizeof value);
            if (h->cmsg_type == IPV6_HOPLIMIT) {
                CHECK(value == hops);
                seen |= 16;
            } else {
                CHECK(h->cmsg_type == IPV6_TCLASS && value == traffic);
                seen |= 32;
            }
        }
    }
    CHECK(seen == (overflow ? 63u : 61u));
}

static void append_control(struct msghdr *msg, int kind, const void *data, size_t length) {
    size_t offset = msg->msg_controllen;
    CHECK(offset + CMSG_SPACE(length) <= sizeof(union ancillary));
    struct cmsghdr *h = (void *)((char *)msg->msg_control + offset);
    *h = (struct cmsghdr){ .cmsg_level=IPPROTO_IPV6, .cmsg_type=kind, .cmsg_len=CMSG_LEN(length) };
    memcpy(CMSG_DATA(h), data, length);
    msg->msg_controllen += CMSG_SPACE(length);
}

int test_ipv6_controls(void) {
    int rx = open6(), tx = open6();
    struct sockaddr_in6 dest = assign(rx, address("::1", 0, 0));
    enable_info(rx);
    set(tx, IPPROTO_IPV6, IPV6_UNICAST_HOPS, 45);
    set(tx, IPPROTO_IPV6, IPV6_TCLASS, 0x34);
    int bad = 256;
    FAILS(setsockopt(tx, IPPROTO_IPV6, IPV6_UNICAST_HOPS, &bad, sizeof bad), EINVAL);
    FAILS(setsockopt(tx, IPPROTO_IPV6, IPV6_TCLASS, &bad, sizeof bad), EINVAL);
    FAILS(setsockopt(tx, IPPROTO_IP, IP_TTL, &bad, sizeof bad), ENOPROTOOPT);
    FAILS(setsockopt(tx, IPPROTO_IPV6, IPV6_RECVPKTINFO, (void *)(uintptr_t)1, 4), EFAULT);
    CHECK(!connect(tx, SA(dest), sizeof dest));
    struct sockaddr_in6 sender = endpoint(tx, 0);
    int hops = 19, traffic = 200;
    union ancillary storage = {0};
    struct iovec vec[2] = {{ "p", 1 }, { "kt", 2 }};
    struct msghdr msg = { .msg_iov=vec, .msg_iovlen=2, .msg_control=&storage };
    struct in6_pktinfo pkt = { .ipi6_ifindex=2, .ipi6_addr=in6addr_loopback };
    append_control(&msg, IPV6_PKTINFO, &pkt, sizeof pkt);
    append_control(&msg, IPV6_HOPLIMIT, &hops, sizeof hops);
    append_control(&msg, IPV6_TCLASS, &traffic, sizeof traffic);
    CHECK(sendmsg(tx, &msg, 0) == 3);
    char result[8];
    struct iovec in = { result, sizeof result };
    struct msghdr out = { .msg_iov=&in, .msg_iovlen=1, .msg_control=(void *)(uintptr_t)1, .msg_controllen=80 };
    FAILS(recvmsg(rx, &out, 0), EFAULT);
    out.msg_control = &storage;
    out.msg_controllen = 1;
    CHECK(recvmsg(rx, &out, MSG_PEEK) == 3 && out.msg_flags == MSG_CTRUNC && !out.msg_controllen);
    check_info(rx, dest, 2, 19, 200, "pkt", 0, &sender);
    msg.msg_controllen = 0;
    pkt.ipi6_ifindex = 8;
    append_control(&msg, IPV6_PKTINFO, &pkt, sizeof pkt);
    FAILS(sendmsg(tx, &msg, 0), ENODEV);
    storage.header.cmsg_len = 1;
    FAILS(sendmsg(tx, &msg, 0), EINVAL);
    empty(rx);
    for (int i = 0; i < 6; ++i) CHECK(write(tx, "x", 1) == 1);
    for (int i = 0; i < 4; ++i) check_info(rx, dest, 2, 45, 0x34, "x", 0, &sender);
    empty(rx);
    CHECK(write(tx, "after", 5) == 5);
    check_info(rx, dest, 2, 45, 0x34, "after", 2, &sender);
    CHECK(!close(rx) && !close(tx));
    puts("ipv6 controls passed");
    return 0;
}

static int membership(int fd, const char *group, unsigned index, int join) {
    struct ipv6_mreq request = {
        .ipv6mr_multiaddr = address(group, 0, 0).sin6_addr,
        .ipv6mr_interface = index,
    };
    return setsockopt(fd, IPPROTO_IPV6, join ? IPV6_JOIN_GROUP : IPV6_LEAVE_GROUP, &request, sizeof request);
}

int test_ipv6_multicast(void) {
    const char group[] = "ff02::cafe";
    struct sockaddr_in6 dest = address(group, 41207, 2);
    int a = open6(), b = open6(), tx = open6();
    CHECK(!membership(a, group, 2, 1));
    CHECK(!endpoint(a, 0).sin6_port);
    FAILS(membership(a, group, 2, 1), EADDRINUSE);
    FAILS(membership(a, "ff02::bee", 2, 0), EADDRNOTAVAIL);
    FAILS(membership(a, "::1", 2, 1), EINVAL);
    FAILS(membership(a, group, 9, 1), ENODEV);
    for (unsigned i = 1; i < 8; ++i) {
        char name[32];
        snprintf(name, sizeof name, "ff02::c00%x", i);
        CHECK(!membership(a, name, 2, 1));
    }
    FAILS(membership(a, "ff02::c008", 2, 1), ENOBUFS);
    FAILS(setsockopt(a, IPPROTO_IPV6, IPV6_LEAVE_GROUP, (void *)(uintptr_t)1, 20), EFAULT);
    set(a, SOL_SOCKET, SO_REUSEADDR, 1);
    struct sockaddr_in6 bound = assign(a, dest);
    CHECK(bound.sin6_scope_id == 2);
    struct sockaddr_in6 any = address("::", 41207, 0);
    FAILS(bind(b, SA(any), sizeof any), EADDRINUSE);
    set(b, SOL_SOCKET, SO_REUSEADDR, 1);
    assign(b, any);
    enable_info(a);
    enable_info(b);
    set(a, IPPROTO_IPV6, IPV6_MULTICAST_ALL, 0);
    CHECK(get(b, IPPROTO_IPV6, IPV6_MULTICAST_ALL) == 1);
    set(tx, IPPROTO_IPV6, IPV6_MULTICAST_IF, 2);
    set(tx, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, 0);
    set(tx, IPPROTO_IPV6, IPV6_UNICAST_HOPS, 89);
    transmit(tx, dest, "hello", 5);
    check_info(a, dest, 2, 0, 0, "hello", 0, NULL);
    check_info(b, dest, 2, 0, 0, "hello", 0, NULL);
    set(tx, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, 0);
    transmit(tx, dest, "quiet", 5);
    empty(a);
    empty(b);
    set(tx, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, 1);
    set(tx, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, 3);
    set(b, IPPROTO_IPV6, IPV6_MULTICAST_ALL, 0);
    transmit(tx, dest, "local", 5);
    check_info(a, dest, 2, 3, 0, "local", 0, NULL);
    empty(b);
    int copy = dup(a);
    CHECK(copy >= 0 && !close(a) && !membership(copy, group, 2, 0));
    set(b, IPPROTO_IPV6, IPV6_MULTICAST_ALL, 1);
    transmit(tx, dest, "gone", 4);
    empty(b);
    CHECK(!membership(b, group, 2, 1));
    transmit(tx, dest, "again", 5);
    check_info(b, dest, 2, 3, 0, "again", 0, NULL);
    empty(copy);
    CHECK(!close(copy) && !close(b) && !close(tx));
    puts("ipv6 multicast passed");
    return 0;
}

int test_ipv6_batches(void) {
    int a = open6(), b = open6(), ep = epoll_create1(EPOLL_CLOEXEC);
    struct sockaddr_in6 dest = assign(a, address("::1", 0, 0));
    CHECK(ep >= 0 && !connect(b, SA(dest), sizeof dest));
    struct epoll_event event = { .events=EPOLLIN | EPOLLET, .data.u64 = 0xcafe };
    CHECK(!epoll_ctl(ep, EPOLL_CTL_ADD, a, &event));
    CHECK(epoll_wait(ep, &event, 1, 0) == 0);
    struct iovec vec[4] = {{"pre",3}, {"fix",3}, {"",0}, {(void *)(uintptr_t)1,1}};
    struct mmsghdr messages[3] = {0};
    messages[0].msg_hdr = (struct msghdr){ .msg_iov=vec, .msg_iovlen=2 };
    messages[1].msg_hdr = (struct msghdr){ .msg_iov=vec+2, .msg_iovlen=1 };
    messages[2].msg_hdr = (struct msghdr){ .msg_iov=vec+3, .msg_iovlen=1 };
    CHECK(sendmmsg(b, messages, 3, 0) == 2);
    CHECK(messages[0].msg_len == 6 && !messages[1].msg_len);
    CHECK(epoll_wait(ep, &event, 1, 200) == 1 && event.data.u64 == 0xcafe && event.events & EPOLLIN);
    char buf[8] = {0};
    vec[0] = (struct iovec){ buf, 2 };
    vec[1] = (struct iovec){ buf + 2, 2 };
    vec[2] = (struct iovec){ buf + 4, 1 };
    struct sockaddr_in6 actual;
    for (unsigned i = 0; i < 2; ++i) {
        messages[i].msg_hdr.msg_name = &actual;
        messages[i].msg_hdr.msg_namelen = sizeof actual;
    }
    CHECK(recvmmsg(a, messages, 3, MSG_DONTWAIT | MSG_TRUNC, NULL) == 2);
    CHECK(messages[0].msg_len == 6 && messages[0].msg_hdr.msg_flags == MSG_TRUNC && !memcmp(buf, "pref", 4));
    CHECK(!messages[1].msg_len && !messages[1].msg_hdr.msg_flags);
    CHECK(actual.sin6_port == endpoint(b, 0).sin6_port && IN6_IS_ADDR_LOOPBACK(&actual.sin6_addr));
    CHECK(epoll_wait(ep, &event, 1, 0) == 0);
    CHECK(write(b, "next", 4) == 4);
    CHECK(epoll_wait(ep, &event, 1, 200) == 1);
    FAILS(recvfrom(a, (void *)(uintptr_t)1, sizeof buf, 0, NULL, NULL), EFAULT);
    CHECK(recv(a, buf, 4, 0) == 4 && !memcmp(buf, "next", 4));
    struct timeval short_wait = { .tv_usec=20000 };
    CHECK(!setsockopt(a, SOL_SOCKET, SO_RCVTIMEO, &short_wait, sizeof short_wait));
    FAILS(read(a, buf, 1), EAGAIN);
    CHECK(!close(ep) && !close(a) && !close(b));
    puts("ipv6 batches passed");
    return 0;
}


enum { workers = 4, rounds = 32 };
struct exchange {
    unsigned worker, round;
    unsigned char bytes[1016];
};
struct route {
    int fd;
    unsigned worker;
};

static void *client6(void *opaque) {
    struct route *route = opaque;
    struct exchange sent = { .worker = route->worker }, reply;
    for (unsigned i = 0; i < rounds; ++i) {
        sent.round = i;
        memset(sent.bytes, route->worker * rounds + i, sizeof sent.bytes);
        CHECK(send(route->fd, &sent, sizeof sent, 0) == sizeof sent);
        CHECK(recv(route->fd, &reply, sizeof reply, 0) == sizeof reply);
        CHECK(!memcmp(&reply, &sent, sizeof reply));
    }
    CHECK(!close(route->fd));
    return NULL;
}

int test_ipv6_race(void) {
    int fd = open6();
    struct sockaddr_in6 dest = assign(fd, address("::1", 0, 0));
    pthread_t threads[workers];
    struct route routes[workers];
    unsigned progress[workers] = {0};
    in_port_t ports[workers];
    for (unsigned i = 0; i < workers; ++i) {
        routes[i] = (struct route){open6(), i};
        CHECK(!connect(routes[i].fd, SA(dest), sizeof dest));
        ports[i] = endpoint(routes[i].fd, 0).sin6_port;
        CHECK(!pthread_create(&threads[i], NULL, client6, routes + i));
    }
    /* At most four unacknowledged packets can occupy the shared queue. */
    for (unsigned i = 0; i < workers * rounds; ++i) {
        struct exchange request;
        struct sockaddr_in6 source;
        socklen_t size = sizeof source;
        CHECK(recvfrom(fd, &request, sizeof request, 0, SA(source), &size) == sizeof request);
        CHECK(size == sizeof source && IN6_IS_ADDR_LOOPBACK(&source.sin6_addr));
        CHECK(request.worker < workers && ports[request.worker] == source.sin6_port);
        CHECK(request.round == progress[request.worker]++);
        transmit(fd, source, &request, sizeof request);
    }
    for (unsigned i = 0; i < workers; ++i) {
        CHECK(!pthread_join(threads[i], NULL) && progress[i] == rounds);
    }
    empty(fd);
    CHECK(!close(fd));
    puts("ipv6 race passed");
    return 0;
}


/* This case runs only with the independent test-ipv6 Ethernet peer. */
int test_ipv6_link(void) {
    int fd = open6();
    struct sockaddr_in6 local = address("2001:db8:ca7e:1:5054:ff:feca:7e15", 42123, 0);
    struct sockaddr_in6 peer = address("2001:db8:ca7e:1::123", 42124, 0);
    struct sockaddr_in6 remote = address("2001:db8:aa::42", 42124, 0);
    for (unsigned i = 0; bind(fd, SA(local), sizeof local); ++i) {
        CHECK(errno == EADDRNOTAVAIL && i < 100);
        usleep(50000);
    }
    enable_info(fd);
    set(fd, IPPROTO_IPV6, IPV6_TCLASS, 0x2c);
    unsigned char payload[1353];
    for (size_t i = 0; i < sizeof payload; ++i) payload[i] = (unsigned char)(7 + 31 * i);
    FAILS(sendto(fd, payload, sizeof payload, 0, SA(peer), sizeof peer), EMSGSIZE);
    ssize_t sent = sendto(fd, payload, 1352, MSG_DONTWAIT, SA(peer), sizeof peer);
    if (sent == -1) {
        CHECK(errno == EAGAIN);
        struct pollfd ready = { .fd=fd, .events=POLLOUT };
        CHECK(poll(&ready, 1, 3000) == 1 && ready.revents == POLLOUT);
        transmit(fd, peer, payload, 1352);
        puts("ipv6 neighbor resolved");
    } else CHECK(sent == 1352);
    check_info(fd, local, 1, 47, 0x18, "mtu", 0, &peer);
    /* The first reply has no checksum and must never reach this socket. */
    transmit(fd, remote, "invalid", 7);
    transmit(fd, remote, "route", 5);
    check_info(fd, local, 1, 47, 0x18, "routed", 0, &remote);
    int rx = open6(), tx = open6();
    const char *name = "ff02::ca7e";
    struct sockaddr_in6 group = assign(rx, address(name, 42125, 1));
    struct sockaddr_in6 router = address("fe80::1", 42124, 1);
    struct sockaddr_in6 link = assign(tx, address("fe80::5054:ff:feca:7e15", 42126, 1));
    enable_info(rx);
    set(rx, IPPROTO_IPV6, IPV6_MULTICAST_ALL, 0);
    CHECK(!membership(rx, name, 1, 1));
    check_info(rx, group, 1, 47, 0x18, "incoming", 0, &router);
    set(tx, IPPROTO_IPV6, IPV6_MULTICAST_IF, 1);
    set(tx, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, 5);
    set(tx, IPPROTO_IPV6, IPV6_TCLASS, 0x1c);
    transmit(tx, group, "multicast", 9);
    check_info(rx, group, 1, 5, 0x1c, "multicast", 0, &link);
    check_info(fd, local, 1, 47, 0x18, "ack", 0, &peer);
    CHECK(!membership(rx, name, 1, 0));
    check_info(fd, local, 1, 47, 0x18, "done", 0, &peer);
    CHECK(!close(tx) && !close(rx));
    struct sockaddr_in6 absent = address("2001:db8:ca7e:1::dead", 42124, 0);
    FAILS(sendto(fd, "missing", 7, 0, SA(absent), sizeof absent), EHOSTUNREACH);
    empty(fd);
    CHECK(!close(fd));
    puts("ipv6 link passed");
    return 0;
}


/* IPv6 listeners, accepted descriptions and stream shutdown. */
static int stream6(int flags) {
    int fd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC | flags, IPPROTO_TCP);
    CHECK(fd >= 0);
    struct timeval wait = { .tv_sec=3 };
    CHECK(!setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof wait));
    return fd;
}

static void same6(struct sockaddr_in6 a, struct sockaddr_in6 b) {
    CHECK(!memcmp(&a, &b, sizeof a));
}

static void ready6(int fd, short events) {
    struct pollfd watch = { .fd=fd, .events=events };
    CHECK(poll(&watch, 1, 3000) == 1 && (watch.revents & events) == events);
}

static void handshake6(int tx, struct sockaddr_in6 peer) {
    FAILS(connect(tx, SA(peer), sizeof peer), EINPROGRESS);
    ready6(tx, POLLOUT);
    CHECK(!get(tx, SOL_SOCKET, SO_ERROR));
    same6(endpoint(tx, 1), peer);
}

int test_ipv6_streams(void) {
    int server = stream6(0);
    CHECK(get(server, SOL_SOCKET, SO_DOMAIN) == AF_INET6);
    CHECK(get(server, SOL_SOCKET, SO_TYPE) == SOCK_STREAM);
    CHECK(get(server, SOL_SOCKET, SO_PROTOCOL) == IPPROTO_TCP);
    set(server, IPPROTO_IPV6, IPV6_V6ONLY, 1);
    struct sockaddr_in6 name = assign(server, address("::", 0, 0));
    struct sockaddr_in6 target = address("::1", ntohs(name.sin6_port), 0);
    CHECK(!listen(server, 3) && get(server, SOL_SOCKET, SO_ACCEPTCONN) == 1);
    int tx = stream6(SOCK_NONBLOCK);
    struct sockaddr_in6 local = assign(tx, address("::1", 0, 0));
    handshake6(tx, target);
    same6(endpoint(tx, 0), local);
    CHECK(get(tx, IPPROTO_IPV6, IPV6_MTU) == 1500);
    ready6(server, POLLIN);
    struct sockaddr_in6 remote;
    socklen_t n = sizeof remote;
    int rx = accept4(server, SA(remote), &n, SOCK_CLOEXEC | SOCK_NONBLOCK);
    CHECK(rx >= 0 && n == sizeof remote && (fcntl(rx, F_GETFD) & FD_CLOEXEC));
    CHECK((fcntl(rx, F_GETFL) & O_NONBLOCK) && get(rx, SOL_SOCKET, SO_DOMAIN) == AF_INET6);
    same6(remote, local);
    same6(endpoint(rx, 0), target);
    same6(endpoint(rx, 1), local);
    CHECK(!close(server));
    int copy = dup(rx);
    CHECK(copy >= 0 && !close(rx));
    char data[16];
    FAILS(read(copy, data, sizeof data), EAGAIN);
    struct iovec piece[] = {{"abc",3}, {"def",3}};
    struct msghdr msg = { .msg_iov=piece, .msg_iovlen=2 };
    CHECK(sendmsg(tx, &msg, MSG_NOSIGNAL) == 6);
    CHECK(!shutdown(tx, SHUT_WR));
    ready6(copy, POLLRDHUP | POLLIN);
    CHECK(recv(copy, data, 6, MSG_PEEK) == 6 && !memcmp(data, "abcdef", 6));
    FAILS(recv(copy, (void *)(uintptr_t)1, 6, 0), EFAULT);
    CHECK(recv(copy, data, 6, 0) == 6 && !memcmp(data, "abcdef", 6));
    CHECK(!read(copy, data, 1) && send(copy, "tail", 4, 0) == 4);
    CHECK(!shutdown(copy, SHUT_WR));
    CHECK(read(tx, data, sizeof data) == 4 && !memcmp(data, "tail", 4));
    CHECK(!read(tx, data, 1));
    FAILS(send(tx, "end", 3, MSG_NOSIGNAL), EPIPE);
    CHECK(!close(tx) && !close(copy));
    puts("ipv6 streams passed");
    return 0;
}


int test_ipv6_dual(void) {
    struct sockaddr_in v4 = {
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons(42310),
    };
    struct sockaddr_in6 v6 = address("::1", 42310, 0);
    int s4 = socket(AF_INET, SOCK_STREAM, 0), s6 = stream6(0);
    CHECK(s4 >= 0 && !bind(s4, SA(v4), sizeof v4) && !listen(s4, 2));
    assign(s6, v6);
    CHECK(!listen(s6, 2));
    int c4 = socket(AF_INET, SOCK_STREAM, 0), c6 = stream6(0);
    CHECK(c4 >= 0 && !connect(c6, SA(v6), sizeof v6));
    struct pollfd watch[] = {{s4,POLLIN,0}, {s6,POLLIN,0}};
    CHECK(poll(watch, 2, 0) == 1 && !watch[0].revents && watch[1].revents == POLLIN);
    CHECK(!connect(c4, SA(v4), sizeof v4) && poll(watch, 2, 10) == 2);
    int a6 = accept(s6, NULL, NULL);
    int a4 = accept(s4, NULL, NULL);
    CHECK(a4 >= 0 && a6 >= 0);
    CHECK(get(a4, SOL_SOCKET, SO_DOMAIN) == AF_INET && get(a6, SOL_SOCKET, SO_DOMAIN) == AF_INET6);
    /* Reuse the same numeric port on all four independent transports. */
    int d4 = socket(AF_INET, SOCK_DGRAM, 0), d6 = open6();
    CHECK(d4 >= 0 && !bind(d4, SA(v4), sizeof v4));
    assign(d6, v6);
    CHECK(sendto(d4, "a", 1, 0, SA(v4), sizeof v4) == 1);
    transmit(d6, v6, "b", 1);
    CHECK(write(c4, "c", 1) == 1 && write(c6, "d", 1) == 1);
    int all[] = { d4, d6, a4, a6 };
    char byte;
    for (unsigned i = 0; i < 4; ++i) {
        ready6(all[i], POLLIN);
        CHECK(read(all[i], &byte, 1) == 1 && byte == (char)('a'+i));
        CHECK(!close(all[i]));
    }
    CHECK(!close(c4) && !close(c6) && !close(s4) && !close(s6));
    puts("ipv6 dual passed");
    return 0;
}

int test_ipv6_stream_errors(void) {
    struct sockaddr_in6 mapped = address("::ffff:127.0.0.1", 42312, 0);
    struct sockaddr_in6 group = address("ff02::3", 42312, 2);
    struct sockaddr_in6 target = address("::1", 42312, 0);
    struct sockaddr_in6 link = address("fe80::abcd", 42312, 0);
    int server = stream6(0), one = 1, zero = 0;
    FAILS(setsockopt(server, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero), EINVAL);
    FAILS(bind(server, SA(group), sizeof group), EINVAL);
    FAILS(bind(server, SA(mapped), sizeof mapped), EAFNOSUPPORT);
    FAILS(bind(server, SA(target), 23), EINVAL);
    FAILS(bind(server, SA(link), sizeof link), EINVAL);
    link.sin6_scope_id = 88;
    FAILS(bind(server, SA(link), sizeof link), ENODEV);
    assign(server, target);
    FAILS(setsockopt(server, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof one), EINVAL);
    CHECK(!listen(server, 2));
    int fd = stream6(0);
    FAILS(bind(fd, SA(target), sizeof target), EADDRINUSE);
    FAILS(connect(fd, SA(mapped), sizeof mapped), EAFNOSUPPORT);
    FAILS(connect(fd, SA(group), sizeof group), EINVAL);
    CHECK(!connect(fd, SA(target), 24));
    socklen_t short_len = 4;
    struct sockaddr_in6 remote;
    memset(&remote, 0xcc, sizeof remote);
    int rx = accept(server, SA(remote), &short_len);
    CHECK(rx >= 0 && short_len == sizeof remote && remote.sin6_family == AF_INET6);
    CHECK(remote.sin6_port == endpoint(fd, 0).sin6_port && remote.sin6_flowinfo == 0xccccccccu);
    CHECK(write(fd, "pending", 7) == 7 && !close(rx));
    ready6(fd, POLLERR);
    socklen_t length = sizeof one;
    FAILS(getsockopt(fd, SOL_SOCKET, SO_ERROR, (void *)(uintptr_t)1, &length), EFAULT);
    CHECK(get(fd, SOL_SOCKET, SO_ERROR) == ECONNRESET && !get(fd, SOL_SOCKET, SO_ERROR));
    CHECK(!close(fd) && !close(server));
    fd = stream6(SOCK_NONBLOCK);
    FAILS(connect(fd, SA(target), sizeof target), EINPROGRESS);
    ready6(fd, POLLERR | POLLOUT);
    CHECK(get(fd, SOL_SOCKET, SO_ERROR) == ECONNREFUSED);
    CHECK(!get(fd, SOL_SOCKET, SO_ERROR));
    CHECK(!close(fd));
    puts("ipv6 stream-errors passed");
    return 0;
}


int test_ipv6_flow(void) {
    int listener = stream6(0);
    struct sockaddr_in6 dest = assign(listener, address("::1", 0, 0));
    CHECK(!listen(listener, 1));
    int tx = stream6(SOCK_NONBLOCK), queued = stream6(SOCK_NONBLOCK);
    handshake6(tx, dest);
    FAILS(connect(queued, SA(dest), sizeof dest), EINPROGRESS);
    struct pollfd watch = { queued, POLLOUT, 0 };
    CHECK(!poll(&watch, 1, 0));
    int rx = accept(listener, NULL, NULL);
    CHECK(rx >= 0);
    same6(endpoint(rx, 1), endpoint(tx, 0));
    int events = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event ev = { .events=EPOLLOUT, .data.fd=queued };
    CHECK(events >= 0 && !epoll_ctl(events, EPOLL_CTL_ADD, queued, &ev));
    CHECK(epoll_wait(events, &ev, 1, 3000) == 1 && ev.data.fd == queued && (ev.events & EPOLLOUT));
    CHECK(!get(queued, SOL_SOCKET, SO_ERROR));
    CHECK(!epoll_ctl(events, EPOLL_CTL_DEL, queued, NULL));
    CHECK(!close(listener));
    ready6(queued, POLLERR);
    CHECK(get(queued, SOL_SOCKET, SO_ERROR) == ECONNRESET);
    CHECK(!close(queued));

    unsigned char block[2048];
    size_t total = 0;
    for (;;) {
        for (size_t i = 0; i < sizeof block; ++i) block[i] = (unsigned char)((i + total) * 19);
        ssize_t n = write(tx, block, sizeof block);
        if (n < 0) {
            CHECK(errno == EAGAIN);
            break;
        }
        CHECK(n > 0 && total < 1024 * 1024);
        total += n;
    }
    CHECK(total >= 8192);
    ev = (struct epoll_event){ .events=EPOLLOUT, .data.fd=tx };
    CHECK(!epoll_ctl(events, EPOLL_CTL_ADD, tx, &ev));
    CHECK(!epoll_wait(events, &ev, 1, 0));
    size_t count = 0;
    for (;;) {
        ssize_t got = read(rx, block, sizeof block);
        CHECK(got >= 0);
        if (!got) break;
        for (ssize_t i = 0; i < got; ++i) CHECK(block[i] == (unsigned char)((i + count) * 19));
        if (!count) {
            CHECK(epoll_wait(events, &ev, 1, 1000) == 1 && ev.data.fd == tx && (ev.events & EPOLLOUT));
            CHECK(!shutdown(tx, SHUT_WR));
        }
        count += got;
    }
    CHECK(count == total);
    CHECK(!shutdown(rx, SHUT_WR) && !close(rx) && !close(tx) && !close(events));
    puts("ipv6 flow passed");
    return 0;
}

struct stream_job {
    int fd;
    unsigned id;
};

static void transfer6(int fd, unsigned id, int send_bytes) {
    unsigned char data[3827];
    const size_t length = 65539 + id * 173;
    size_t count = 0;
    while (count < length) {
        size_t size = length - count;
        if (size > sizeof data) size = sizeof data;
        if (send_bytes) {
            for (size_t i = 0; i < size; ++i) data[i] = (unsigned char)(id * 37 + (count + i) * 17);
        }
        ssize_t n = send_bytes ? write(fd, data, size) : read(fd, data, size);
        CHECK(n > 0 && n <= (ssize_t)size);
        if (!send_bytes) {
            for (ssize_t i = 0; i < n; ++i) CHECK(data[i] == (unsigned char)(id * 37 + (count + i) * 17));
        }
        count += n;
    }
    if (send_bytes) CHECK(!shutdown(fd, SHUT_WR));
    else CHECK(!read(fd, data, 1));
}

static void *transfer_worker6(void *opaque) {
    const struct stream_job *job = opaque;
    transfer6(job->fd, job->id, 1);
    transfer6(job->fd, job->id + workers, 0);
    CHECK(!close(job->fd));
    return NULL;
}

int test_ipv6_parallel(void) {
    int server = stream6(0);
    struct sockaddr_in6 dest = assign(server, address("::1", 0, 0));
    CHECK(!listen(server, workers));
    int accepted[workers];
    pthread_t threads[workers];
    struct stream_job jobs[workers];
    for (unsigned i = 0; i < workers; ++i) {
        jobs[i] = (struct stream_job){stream6(0), i};
        CHECK(!connect(jobs[i].fd, SA(dest), sizeof dest));
        accepted[i] = accept(server, NULL, NULL);
        CHECK(accepted[i] >= 0);
        same6(endpoint(accepted[i], 1), endpoint(jobs[i].fd, 0));
        CHECK(!pthread_create(threads + i, NULL, transfer_worker6, jobs + i));
    }
    CHECK(!close(server));
    for (unsigned j = 0; j < workers; ++j) {
        const unsigned i = workers - 1 - j;
        transfer6(accepted[i], i, 0);
        transfer6(accepted[i], i + workers, 1);
        CHECK(!pthread_join(threads[i], NULL));
        CHECK(!close(accepted[i]));
    }
    puts("ipv6 parallel passed");
    return 0;
}


/* A private router answers the active open and then starts a connection
 * in the opposite direction. This probe needs the test-ipv6 peer. */
int test_ipv6_wire(void) {
    struct sockaddr_in6 remote = address("2001:db8:aa::42", 42401, 0);
    struct sockaddr_in6 local = address("2001:db8:ca7e:1:5054:ff:feca:7e15", 42402, 0);
    int fd = stream6(SOCK_NONBLOCK);
    handshake6(fd, remote);
    CHECK(get(fd, IPPROTO_IPV6, IPV6_MTU) == 1400);
    struct sockaddr_in6 name = endpoint(fd, 0);
    CHECK(name.sin6_port && !memcmp(&local.sin6_addr, &name.sin6_addr, 16));
    CHECK(!fcntl(fd, F_SETFL, 0));
    unsigned char sent[4333], seen[sizeof sent];
    for (size_t i = 0; i < sizeof sent; ++i) sent[i] = (unsigned char)(31 * i + 3);
    size_t bytes = 0;
    while (bytes < sizeof sent) {
        ssize_t n = write(fd, sent + bytes, sizeof sent - bytes);
        CHECK(n > 0);
        bytes += n;
    }
    CHECK(!shutdown(fd, SHUT_WR));
    bytes = 0;
    while (bytes < sizeof seen) {
        ssize_t n = read(fd, seen + bytes, sizeof seen - bytes);
        CHECK(n > 0);
        bytes += n;
    }
    CHECK(!memcmp(sent, seen, sizeof seen) && !read(fd, seen, 1));
    CHECK(!close(fd));

    int listener = stream6(0);
    same6(assign(listener, local), local);
    CHECK(!listen(listener, 2));
    int udp = open6();
    struct sockaddr_in6 control = address("2001:db8:aa::42", 42405, 0);
    transmit(udp, control, "listen", 6);
    struct sockaddr_in6 peer;
    socklen_t len = sizeof peer;
    int child = accept4(listener, SA(peer), &len, SOCK_CLOEXEC);
    CHECK(child >= 0 && len == sizeof peer);
    same6(peer, address("2001:db8:aa::42", 42403, 0));
    same6(endpoint(child, 0), local);
    CHECK(!close(listener));
    CHECK(get(child, IPPROTO_IPV6, IPV6_MTU) == 1400);
    CHECK(read(child, seen, sizeof seen) == 9 && !memcmp(seen, "in\0bound!", 9));
    CHECK(!read(child, seen, 1));
    CHECK(write(child, "back\0link", 9) == 9);
    CHECK(!shutdown(child, SHUT_WR) && !close(child));
    /* A second inbound SYN is for a closed port. The peer confirms
     * receipt of a correctly sequenced reset on the control socket. */
    transmit(udp, control, "closed", 6);
    CHECK(read(udp, seen, sizeof seen) == 7 && !memcmp(seen, "refused", 7));
    CHECK(!close(udp));

    int missing = stream6(SOCK_NONBLOCK);
    struct sockaddr_in6 absent = address("2001:db8:ca7e:1::dead", 42401, 0);
    FAILS(connect(missing, SA(absent), sizeof absent), EINPROGRESS);
    ready6(missing, POLLOUT);
    CHECK(get(missing, SOL_SOCKET, SO_ERROR) == EHOSTUNREACH);
    CHECK(!close(missing));
    puts("ipv6 wire passed");
    return 0;
}

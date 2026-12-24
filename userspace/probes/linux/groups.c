/* Linux IPv4 broadcast and multicast tests. Sockets own their subscriptions
 * and all descriptors are released before the next independent probe. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>
#include "cmsg_helpers.h"

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "IPv4 groups line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#define SA(addr) ((struct sockaddr *)&(addr))
#define GROUP 0xef010203u
#define OTHER 0xef810203u

static struct sockaddr_in endpoint(unsigned ip, unsigned port) {
    return (struct sockaddr_in) {
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(ip), .sin_port = htons(port),
    };
}

static int datagram(void) {
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    CHECK(fd >= 0);
    struct timeval tv = { .tv_sec = 2 };
    CHECK(!setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv));
    return fd;
}

static int get(int fd, int level, int option) {
    int actual = -1;
    socklen_t len = sizeof actual;
    CHECK(!getsockopt(fd, level, option, &actual, &len) && len == sizeof actual);
    return actual;
}

static void set(int fd, int level, int option, int value) {
    CHECK(!setsockopt(fd, level, option, &value, sizeof value));
    CHECK(get(fd, level, option) == value);
}

static struct sockaddr_in local_name(int fd) {
    struct sockaddr_in addr;
    socklen_t len = sizeof addr;
    CHECK(!getsockname(fd, SA(addr), &len) && len == sizeof addr);
    return addr;
}

static unsigned assign(int fd, unsigned ip, unsigned port) {
    struct sockaddr_in addr = endpoint(ip, port);
    CHECK(!bind(fd, SA(addr), sizeof addr));
    struct sockaddr_in result = local_name(fd);
    CHECK(result.sin_addr.s_addr == addr.sin_addr.s_addr && result.sin_port);
    return ntohs(result.sin_port);
}

static int membership(int fd, unsigned group, int index, int join) {
    struct ip_mreqn m = { .imr_multiaddr.s_addr = htonl(group), .imr_ifindex = index };
    return setsockopt(fd, IPPROTO_IP, join ? IP_ADD_MEMBERSHIP : IP_DROP_MEMBERSHIP, &m, sizeof m);
}

static void select_loopback(int fd) {
    struct in_addr local = { .s_addr = htonl(INADDR_LOOPBACK) };
    CHECK(!setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &local, sizeof local));
    CHECK((unsigned)get(fd, IPPROTO_IP, IP_MULTICAST_IF) == local.s_addr);
}

static void transmit(int fd, struct sockaddr_in dest, const char *payload) {
    size_t count = strlen(payload);
    CHECK(sendto(fd, payload, count, 0, SA(dest), sizeof dest) == (ssize_t)count);
}

static void expect(int fd, const char *payload) {
    char data[64];
    CHECK(recv(fd, data, sizeof data, 0) == (ssize_t)strlen(payload));
    CHECK(!memcmp(data, payload, strlen(payload)));
}

static void empty(int fd) {
    char data;
    FAILS(recv(fd, &data, sizeof data, MSG_DONTWAIT), EAGAIN);
}

int test_group_options(void) {
    int fd = datagram();
    CHECK(!get(fd, SOL_SOCKET, SO_REUSEADDR));
    CHECK(!get(fd, SOL_SOCKET, SO_BROADCAST));
    CHECK(get(fd, IPPROTO_IP, IP_MULTICAST_TTL) == 1);
    CHECK(get(fd, IPPROTO_IP, IP_MULTICAST_LOOP) == 1);
    CHECK(get(fd, IPPROTO_IP, IP_MULTICAST_ALL) == 1);
    CHECK(!get(fd, IPPROTO_IP, IP_MULTICAST_IF));
    int alias = dup(fd);
    CHECK(alias >= 0);
    set(alias, SOL_SOCKET, SO_REUSEADDR, 1);
    CHECK(get(fd, SOL_SOCKET, SO_REUSEADDR) == 1);
    unsigned char ttl = 44;
    CHECK(!setsockopt(alias, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof ttl));
    CHECK(get(fd, IPPROTO_IP, IP_MULTICAST_TTL) == ttl);
    ttl = 0;
    socklen_t len = 1;
    CHECK(!getsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, &len) && len == 1 && ttl == 44);
    int invalid = 256;
    FAILS(setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &invalid, sizeof invalid), EINVAL);
    CHECK(get(fd, IPPROTO_IP, IP_MULTICAST_TTL) == 44);
    invalid = -1;
    CHECK(!setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &invalid, sizeof invalid));
    CHECK(get(fd, IPPROTO_IP, IP_MULTICAST_TTL) == 1);
    FAILS(setsockopt(fd, IPPROTO_IP, IP_MULTICAST_ALL, &invalid, sizeof invalid), EINVAL);
    FAILS(setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &ttl, 1), EINVAL);
    FAILS(setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, NULL, 4), EFAULT);
    FAILS(setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, NULL, 12), EFAULT);
    FAILS(setsockopt(fd, IPPROTO_IP, IP_DROP_MEMBERSHIP, &invalid, sizeof invalid), EINVAL);
    FAILS(membership(fd, INADDR_LOOPBACK, 2, 1), EINVAL);
    FAILS(membership(fd, GROUP, 404, 1), ENODEV);
    FAILS(membership(fd, GROUP, 2, 0), EADDRNOTAVAIL);
    struct ip_mreq short_req = {
        .imr_multiaddr.s_addr = htonl(GROUP),
        .imr_interface.s_addr = htonl(INADDR_LOOPBACK),
    };
    CHECK(!setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &short_req, sizeof short_req));
    CHECK(!local_name(fd).sin_port);
    FAILS(membership(alias, GROUP, 2, 1), EADDRINUSE);
    for (unsigned i = 1; i < 8; ++i) CHECK(!membership(alias, GROUP + i, 2, 1));
    FAILS(membership(fd, GROUP + 8, 2, 1), ENOBUFS);
    CHECK(!membership(alias, GROUP + 4, 2, 0));
    CHECK(!membership(fd, GROUP + 8, 2, 1));
    CHECK(!close(fd));
    CHECK(!membership(alias, GROUP, 2, 0));
    CHECK(!local_name(alias).sin_port);
    CHECK(assign(alias, 0, 0) != 0);
    CHECK(!close(alias));
    puts("group options passed");
    return 0;
}

static int reusable(void) {
    int fd = datagram();
    set(fd, SOL_SOCKET, SO_REUSEADDR, 1);
    return fd;
}

int test_group_fanout(void) {
    int a = reusable(), b = reusable(), c = reusable(), tx = datagram();
    CHECK(!membership(a, GROUP, 2, 1));
    unsigned port = assign(a, 0, 0);
    CHECK(assign(b, 0, port) == port);
    CHECK(assign(c, GROUP, port) == port);
    struct sockaddr_in dest = endpoint(GROUP, port);
    struct sockaddr_in any = endpoint(0, port);
    FAILS(bind(tx, SA(any), sizeof any), EADDRINUSE);
    set(c, IPPROTO_IP, IP_MULTICAST_ALL, 0);
    select_loopback(tx);
    transmit(tx, dest, "joined");
    expect(a, "joined");
    expect(b, "joined");
    empty(c);
    set(b, IPPROTO_IP, IP_MULTICAST_ALL, 0);
    CHECK(!membership(c, GROUP, 2, 1));
    transmit(tx, dest, "explicit");
    expect(a, "explicit");
    empty(b);
    expect(c, "explicit");
    transmit(tx, endpoint(OTHER, port), "other");
    empty(a);
    empty(b);
    empty(c);

    set(tx, IPPROTO_IP, IP_MULTICAST_LOOP, 0);
    transmit(tx, dest, "suppressed");
    empty(a);
    empty(c);
    set(tx, IPPROTO_IP, IP_MULTICAST_LOOP, 1);
    set(tx, IPPROTO_IP, IP_MULTICAST_TTL, 0);
    CHECK(!connect(tx, SA(dest), sizeof dest));
    CHECK(local_name(tx).sin_addr.s_addr == htonl(INADDR_LOOPBACK));
    for (unsigned i = 0; i < 7; ++i) {
        CHECK(write(tx, &i, sizeof i) == sizeof i);
        unsigned actual = 99;
        CHECK(read(a, &actual, sizeof actual) == sizeof actual && actual == i);
    }
    for (unsigned i = 0; i < 4; ++i) {
        unsigned actual = 99;
        CHECK(read(c, &actual, sizeof actual) == sizeof actual && actual == i);
    }
    empty(c);
    CHECK(!get(tx, SOL_SOCKET, SO_ERROR));
    transmit(tx, dest, "");
    expect(a, "");
    expect(c, "");

    CHECK(!membership(a, GROUP, 2, 0));
    set(a, IPPROTO_IP, IP_MULTICAST_ALL, 0);
    transmit(tx, dest, "last");
    empty(a);
    expect(c, "last");
    CHECK(!close(c));
    set(b, IPPROTO_IP, IP_MULTICAST_ALL, 1);
    transmit(tx, dest, "gone");
    empty(b);

    struct sockaddr_in local = endpoint(INADDR_LOOPBACK, port);
    transmit(tx, local, "unicast");
    expect(b, "unicast");
    empty(a);
    /* Delivery chooses one listener, but a quoted error follows its sender. */
    struct sockaddr_in closed = endpoint(INADDR_LOOPBACK, 43400);
    CHECK(!connect(a, SA(closed), sizeof closed) && !connect(b, SA(closed), sizeof closed));
    CHECK(write(a, "same", 4) == 4);
    CHECK(!get(b, SOL_SOCKET, SO_ERROR) && get(a, SOL_SOCKET, SO_ERROR) == ECONNREFUSED);
    CHECK(write(b, "same", 4) == 4);
    CHECK(!get(a, SOL_SOCKET, SO_ERROR) && get(b, SOL_SOCKET, SO_ERROR) == ECONNREFUSED);
    CHECK(!close(tx) && !close(a) && !close(b));
    puts("group fanout passed");
    return 0;
}

int test_group_lifetime(void) {
    int rx = reusable(), tx = datagram();
    unsigned port = assign(rx, 0, 0);
    struct sockaddr_in group = endpoint(GROUP, port);
    select_loopback(tx);
    CHECK(!membership(rx, GROUP, 2, 1));
    set(rx, IPPROTO_IP, IP_MULTICAST_ALL, 0);
    int alias = dup(rx);
    CHECK(alias >= 0 && !close(rx));
    int child = fork();
    CHECK(child >= 0);
    if (!child) {
        transmit(tx, group, "child");
        CHECK(!membership(alias, GROUP, 2, 0));
        _exit(0);
    }
    int status = -1;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    expect(alias, "child");
    transmit(tx, group, "absent");
    empty(alias);
    CHECK(!membership(alias, GROUP, 2, 1));
    transmit(tx, group, "after");
    expect(alias, "after");
    CHECK(!close(alias));
    for (int i = 0; i < 40; ++i) {
        rx = datagram();
        CHECK(!membership(rx, GROUP, 2, 1));
        CHECK(assign(rx, 0, port) == port);
        transmit(tx, group, "fresh");
        expect(rx, "fresh");
        empty(rx);
        CHECK(!close(rx));
    }
    CHECK(!close(tx));
    puts("group lifetime passed");
    return 0;
}

static void packet_info(int fd, unsigned group, unsigned address, int index, int ttl, const char *payload) {
    char data[96];
    struct iovec vec = { data, sizeof data };
    union { struct cmsghdr hdr; unsigned char bytes[128]; } c;
    struct sockaddr_in source;
    struct msghdr msg = {
        .msg_name = &source, .msg_namelen = sizeof source, .msg_iov = &vec, .msg_iovlen = 1,
        .msg_control = &c, .msg_controllen = sizeof c,
    };
    ssize_t got = recvmsg(fd, &msg, 0);
    CHECK(got == (ssize_t)strlen(payload) && !memcmp(data, payload, got) && !msg.msg_flags);
    if (address == 0xc000022a && index == 1) {
        CHECK(source.sin_family == AF_INET && msg.msg_namelen == sizeof source);
        CHECK(ntohl(source.sin_addr.s_addr) == (ttl == 25 ? 0xc0000201 : address));
        CHECK(ntohs(source.sin_port) == (ttl == 25 ? 43125 : 43124));
    }
    int seen = 0;
    for (struct cmsghdr *h = CMSG_FIRSTHDR(&msg); h; h = next_header(&msg, h)) {
        CHECK(h->cmsg_level == IPPROTO_IP);
        if (h->cmsg_type == IP_PKTINFO) {
            struct in_pktinfo info;
            CHECK(h->cmsg_len == CMSG_LEN(sizeof info));
            memcpy(&info, CMSG_DATA(h), sizeof info);
            CHECK(info.ipi_ifindex == index && info.ipi_addr.s_addr == htonl(group));
            CHECK(info.ipi_spec_dst.s_addr == htonl(address));
            seen |= 1;
        } else if (h->cmsg_type == IP_TTL) {
            int actual;
            CHECK(h->cmsg_len == CMSG_LEN(sizeof actual));
            memcpy(&actual, CMSG_DATA(h), sizeof actual);
            CHECK(actual == ttl);
            seen |= 2;
        } else CHECK(0);
    }
    CHECK(seen == 3);
}

int test_group_interfaces(void) {
    int a = reusable(), b = reusable(), tx = datagram();
    unsigned port = assign(a, 0, 0);
    CHECK(assign(b, 0, port) == port);
    set(a, IPPROTO_IP, IP_MULTICAST_ALL, 0);
    set(b, IPPROTO_IP, IP_MULTICAST_ALL, 0);
    set(a, IPPROTO_IP, IP_PKTINFO, 1);
    set(a, IPPROTO_IP, IP_RECVTTL, 1);
    CHECK(!membership(a, GROUP, 2, 1) && !membership(b, GROUP, 1, 1));
    struct sockaddr_in dest = endpoint(GROUP, port);
    struct ip_mreqn output = { .imr_ifindex = 2 };
    CHECK(!setsockopt(tx, IPPROTO_IP, IP_MULTICAST_IF, &output, sizeof output));
    set(tx, IPPROTO_IP, IP_MULTICAST_TTL, 19);
    transmit(tx, dest, "local");
    packet_info(a, GROUP, INADDR_LOOPBACK, 2, 19, "local");
    empty(b);
    output.imr_ifindex = 1;
    CHECK(!setsockopt(tx, IPPROTO_IP, IP_MULTICAST_IF, &output, sizeof output));
    set(tx, IPPROTO_IP, IP_MULTICAST_TTL, 0);
    transmit(tx, dest, "ethernet");
    empty(a);
    expect(b, "ethernet");

    output.imr_ifindex = 2;
    output.imr_address.s_addr = htonl(0x7f090807u);
    CHECK(!setsockopt(tx, IPPROTO_IP, IP_MULTICAST_IF, &output, sizeof output));
    CHECK((unsigned)get(tx, IPPROTO_IP, IP_MULTICAST_IF) == htonl(0x7f090807u));
    output.imr_ifindex = 1;
    FAILS(setsockopt(tx, IPPROTO_IP, IP_MULTICAST_IF, &output, sizeof output), ENODEV);
    CHECK((unsigned)get(tx, IPPROTO_IP, IP_MULTICAST_IF) == htonl(0x7f090807u));
    transmit(tx, dest, "zero");
    packet_info(a, GROUP, 0x7f090807u, 2, 0, "zero");
    empty(b);
    CHECK(!close(a) && !close(b) && !close(tx));
    puts("group interfaces passed");
    return 0;
}

int test_group_broadcast(void) {
    int tx = datagram();
    struct sockaddr_in limited = endpoint(INADDR_BROADCAST, 45122);
    FAILS(connect(tx, SA(limited), sizeof limited), EACCES);
    CHECK(!local_name(tx).sin_port);
    FAILS(sendto(tx, "x", 1, 0, SA(limited), sizeof limited), EACCES);
    CHECK(!close(tx));
    puts("group broadcast passed");
    return 0;
}

struct receiver {
    int fd;
    int ack;
    pthread_barrier_t *gate;
};

enum { rounds = 96, readers = 3 };

static void *receive_packets(void *arg) {
    struct receiver *r = arg;
    unsigned char bytes[1472];
    int rc = pthread_barrier_wait(r->gate);
    CHECK(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
    for (unsigned i = 0; i < rounds; ++i) {
        CHECK(recv(r->fd, bytes, sizeof bytes, 0) == sizeof bytes);
        for (unsigned j = 0; j < sizeof bytes; ++j) CHECK(bytes[j] == (unsigned char)(i + j));
        CHECK(write(r->ack, "y", 1) == 1);
    }
    return NULL;
}

int test_group_race(void) {
    int tx = datagram(), ack[2];
    select_loopback(tx);
    CHECK(!pipe(ack));
    pthread_barrier_t gate;
    CHECK(!pthread_barrier_init(&gate, NULL, readers + 1));
    pthread_t threads[readers];
    struct receiver peers[readers];
    unsigned port = 0;
    for (unsigned i = 0; i < readers; ++i) {
        int fd = reusable();
        set(fd, IPPROTO_IP, IP_MULTICAST_ALL, 0);
        port = assign(fd, 0, port);
        CHECK(!membership(fd, GROUP, 2, 1));
        peers[i] = (struct receiver){ fd, ack[1], &gate };
        CHECK(!pthread_create(&threads[i], NULL, receive_packets, &peers[i]));
    }
    struct sockaddr_in target = endpoint(GROUP, port);
    unsigned char bytes[1472];
    struct iovec vec[64];
    for (unsigned i = 0; i < 64; ++i) vec[i] = (struct iovec){ bytes + i * 23, 23 };
    struct mmsghdr msg = {
        .msg_hdr = { .msg_name = &target, .msg_namelen = sizeof target,
                     .msg_iov = vec, .msg_iovlen = 64 },
    };
    int rc = pthread_barrier_wait(&gate);
    CHECK(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
    for (unsigned i = 0; i < rounds; ++i) {
        if (i % 8 == 0) usleep(2000);
        for (unsigned j = 0; j < sizeof bytes; ++j) bytes[j] = (unsigned char)(i + j);
        CHECK(sendmmsg(tx, &msg, 1, 0) == 1 && msg.msg_len == sizeof bytes);
        for (unsigned j = 0; j < readers; ++j) {
            struct pollfd event = { ack[0], POLLIN, 0 };
            CHECK(poll(&event, 1, 2000) == 1);
            char ch;
            CHECK(read(ack[0], &ch, 1) == 1 && ch == 'y');
        }
    }
    for (unsigned i = 0; i < readers; ++i) {
        CHECK(!pthread_join(threads[i], NULL));
        CHECK(!close(peers[i].fd));
    }
    CHECK(!close(ack[0]) && !close(ack[1]) && !close(tx));
    CHECK(!pthread_barrier_destroy(&gate));
    puts("group race passed");
    return 0;
}

/* Only used with the isolated Ethernet fixture in test-groups. */
int test_group_link(void) {
    const unsigned guest = 0xc000022a;
    int rx = datagram(), tx = datagram();
    set(rx, IPPROTO_IP, IP_PKTINFO, 1);
    set(rx, IPPROTO_IP, IP_RECVTTL, 1);
    set(rx, IPPROTO_IP, IP_MULTICAST_ALL, 0);
    set(tx, IPPROTO_IP, IP_MULTICAST_LOOP, 0);
    set(tx, IPPROTO_IP, IP_MULTICAST_TTL, 13);
    set(tx, IPPROTO_IP, IP_TTL, 22);
    CHECK(assign(rx, INADDR_ANY, 43123) == 43123);
    struct sockaddr_in local = endpoint(guest, 43124);
    for (int i = 0; bind(tx, SA(local), sizeof local); ++i) {
        CHECK(i < 100 && errno == EADDRNOTAVAIL);
        usleep(50000);
    }
    CHECK(!membership(rx, GROUP, 1, 1));
    packet_info(rx, GROUP, guest, 1, 25, "joined");
    struct sockaddr_in limited = endpoint(INADDR_BROADCAST, 43123);
    struct sockaddr_in directed = endpoint(0xc00002ff, 43123);
    FAILS(sendto(tx, "no", 2, 0, SA(directed), sizeof directed), EACCES);
    set(tx, SOL_SOCKET, SO_BROADCAST, 1);
    transmit(tx, limited, "limited");
    packet_info(rx, INADDR_BROADCAST, guest, 1, 22, "limited");
    packet_info(rx, INADDR_BROADCAST, guest, 1, 25, "limited-ack");
    transmit(tx, directed, "directed");
    packet_info(rx, 0xc00002ff, guest, 1, 22, "directed");
    packet_info(rx, 0xc00002ff, guest, 1, 25, "directed-ack");
    set(tx, SOL_SOCKET, SO_BROADCAST, 0);
    FAILS(sendto(tx, "no", 2, 0, SA(limited), sizeof limited), EACCES);
    transmit(tx, endpoint(GROUP, 43123), "group");
    packet_info(rx, GROUP, guest, 1, 25, "group-ack");
    set(tx, IPPROTO_IP, IP_MULTICAST_TTL, 0);
    set(tx, IPPROTO_IP, IP_MULTICAST_LOOP, 1);
    transmit(tx, endpoint(GROUP, 43123), "private");
    packet_info(rx, GROUP, guest, 1, 0, "private");
    CHECK(!membership(rx, GROUP, 1, 0));
    packet_info(rx, INADDR_BROADCAST, guest, 1, 25, "left");
    empty(rx);
    CHECK(!close(rx) && !close(tx));
    puts("group link passed");
    return 0;
}

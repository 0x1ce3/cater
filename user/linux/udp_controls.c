/* Exercise the Linux socket headers in both musl runtimes against a real peer.
 * Each case owns its socket and waits for a reply before reusing buffers. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include "cmsg_helpers.h"

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "udp control line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

union controls {
    struct cmsghdr align;
    unsigned char bytes[256];
};

static void option(int fd, int level, int name, int value) {
    CHECK(setsockopt(fd, level, name, &value, sizeof value) == 0);
    socklen_t length = sizeof value;
    int readback = -1;
    CHECK(getsockopt(fd, level, name, &readback, &length) == 0);
    CHECK(length == sizeof value && readback == value);
}

static void append(struct msghdr *msg, int type, const void *data, size_t len) {
    unsigned char *bytes = msg->msg_control;
    struct cmsghdr *header = (void *)(bytes + msg->msg_controllen);
    header->cmsg_type = type;
    header->cmsg_level = IPPROTO_IP;
    header->cmsg_len = CMSG_LEN(len);
    memcpy(CMSG_DATA(header), data, len);
    msg->msg_controllen += CMSG_SPACE(len);
}

static struct timespec inspect(struct msghdr *msg, const struct sockaddr_in *local) {
    struct timespec arrival = {0};
    unsigned seen = 0;
    CHECK(msg->msg_flags == 0);
    for (struct cmsghdr *c = CMSG_FIRSTHDR(msg); c; c = next_header(msg, c)) {
        const unsigned char *data = CMSG_DATA(c);
        if (c->cmsg_level == SOL_SOCKET) {
            CHECK(c->cmsg_type == SCM_TIMESTAMPNS && c->cmsg_len == CMSG_LEN(sizeof arrival));
            memcpy(&arrival, data, sizeof arrival);
            CHECK(arrival.tv_nsec >= 0 && arrival.tv_nsec < 1000000000);
            CHECK(arrival.tv_sec || arrival.tv_nsec);
            seen |= 1;
            continue;
        }
        CHECK(c->cmsg_level == IPPROTO_IP);
        switch (c->cmsg_type) {
        case IP_PKTINFO: {
            struct in_pktinfo info;
            CHECK(c->cmsg_len == CMSG_LEN(sizeof info));
            memcpy(&info, data, sizeof info);
            CHECK(info.ipi_ifindex == 1 && info.ipi_addr.s_addr == local->sin_addr.s_addr);
            CHECK(info.ipi_spec_dst.s_addr == local->sin_addr.s_addr);
            seen |= 2;
            break;
        }
        case IP_TTL: {
            int ttl;
            CHECK(c->cmsg_len == CMSG_LEN(sizeof ttl));
            memcpy(&ttl, data, sizeof ttl);
            CHECK(ttl > 0 && ttl <= 255);
            seen |= 4;
            break;
        }
        case IP_TOS:
            CHECK(c->cmsg_len == CMSG_LEN(1));
            seen |= 8;
            break;
        case IP_ORIGDSTADDR: {
            struct sockaddr_in address;
            CHECK(c->cmsg_len == CMSG_LEN(sizeof address));
            memcpy(&address, data, sizeof address);
            CHECK(address.sin_family == AF_INET && address.sin_port == local->sin_port);
            CHECK(address.sin_addr.s_addr == local->sin_addr.s_addr);
            seen |= 16;
            break;
        }
        default: CHECK(0);
        }
    }
    CHECK(seen == 31);
    return arrival;
}

static void invalid(int fd, struct msghdr *msg) {
    struct msghdr bad = *msg;
    bad.msg_control = (void *)(uintptr_t)1;
    /* musl copies the controls before entry, so test usercopy faults directly. */
    CHECK(syscall(SYS_sendmsg, fd, &bad, 0) == -1 && errno == EFAULT);
    bad.msg_controllen = 257;
    CHECK(syscall(SYS_sendmsg, fd, &bad, 0) == -1 && errno == EMSGSIZE);
    bad = *msg;
    struct cmsghdr *first = CMSG_FIRSTHDR(&bad);
    const size_t saved = first->cmsg_len;
    first->cmsg_len = UINT32_MAX;
    CHECK(sendmsg(fd, &bad, 0) == -1 && errno == EINVAL);
    first->cmsg_len = saved;
    struct in_pktinfo info;
    memcpy(&info, CMSG_DATA(first), sizeof info);
    info.ipi_ifindex = 404;
    memcpy(CMSG_DATA(first), &info, sizeof info);
    CHECK(sendmsg(fd, &bad, 0) == -1 && errno == ENODEV);
    info.ipi_ifindex = 1;
    struct in_addr source = info.ipi_spec_dst;
    info.ipi_spec_dst.s_addr = htonl(0xc0000211);
    memcpy(CMSG_DATA(first), &info, sizeof info);
    CHECK(sendmsg(fd, &bad, 0) == -1 && errno == EADDRNOTAVAIL);
    info.ipi_spec_dst = source;
    memcpy(CMSG_DATA(first), &info, sizeof info);
    struct cmsghdr *second = next_header(&bad, first);
    CHECK(second && second->cmsg_type == IP_TTL);
    int ttl = 0;
    memcpy(CMSG_DATA(second), &ttl, sizeof ttl);
    CHECK(sendmsg(fd, &bad, 0) == -1 && errno == EINVAL);
    ttl = 47;
    memcpy(CMSG_DATA(second), &ttl, sizeof ttl);
}

static void batches(int fd, struct msghdr *send, const struct sockaddr_in *local) {
    struct mmsghdr outbound[2] = { { .msg_hdr = *send }, { .msg_hdr = *send } };
    outbound[1].msg_hdr.msg_controllen = 9;
    /* 64-bit musl normally expands sendmmsg into a loop of sendmsg calls. */
    CHECK(syscall(SYS_sendmmsg, fd, outbound, 2, 0) == 1 && outbound[0].msg_len == 8);
    CHECK(outbound[1].msg_len == 0);
    outbound[1].msg_hdr.msg_controllen = 0;
    CHECK(sendmmsg(fd, outbound + 1, 1, 0) == 1);
    char data[2][8];
    struct iovec vectors[2] = { {data[0], 8}, {data[1], 8} };
    union controls control[2];
    struct mmsghdr incoming[2] = {0};
    for (int i = 0; i < 2; ++i) {
        incoming[i].msg_hdr.msg_iov = &vectors[i];
        incoming[i].msg_hdr.msg_iovlen = 1;
        incoming[i].msg_hdr.msg_control = &control[i];
        incoming[i].msg_hdr.msg_controllen = sizeof control[i];
    }
    incoming[1].msg_hdr.msg_control = (void *)(uintptr_t)1;
    CHECK(recvmmsg(fd, incoming, 2, 0, NULL) == 1);
    CHECK(incoming[0].msg_len == 8 && !memcmp(data[0], "controls", 8));
    inspect(&incoming[0].msg_hdr, local);
    incoming[1].msg_hdr.msg_control = &control[1];
    incoming[1].msg_hdr.msg_controllen = sizeof control[1];
    CHECK(recvmmsg(fd, incoming + 1, 1, 0, NULL) == 1);
    CHECK(incoming[1].msg_len == 8 && !memcmp(data[1], "controls", 8));
    inspect(&incoming[1].msg_hdr, local);
}

int test_udp_controls(const char *gateway) {
    const int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    CHECK(fd >= 0);
    struct sockaddr_in peer = { .sin_family = AF_INET, .sin_port = htons(53536) };
    CHECK(inet_pton(AF_INET, gateway, &peer.sin_addr) == 1);
    CHECK(connect(fd, (void *)&peer, sizeof peer) == 0);
    struct sockaddr_in local = {0};
    socklen_t length = sizeof local;
    CHECK(getsockname(fd, (void *)&local, &length) == 0);
    const struct timeval timeout = { .tv_sec = 3 };
    CHECK(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout) == 0);
    option(fd, IPPROTO_IP, IP_PKTINFO, 1);
    option(fd, IPPROTO_IP, IP_RECVTTL, 1);
    option(fd, IPPROTO_IP, IP_RECVTOS, 1);
    option(fd, IPPROTO_IP, IP_RECVORIGDSTADDR, 1);
    option(fd, SOL_SOCKET, SO_TIMESTAMPNS, 1);
    option(fd, SOL_SOCKET, SO_RXQ_OVFL, 1);
    option(fd, IPPROTO_IP, IP_TTL, 69);
    option(fd, IPPROTO_IP, IP_TOS, 8);

    union controls tx = {0}, rx = {0};
    struct iovec vector = { "controls", 8 };
    struct msghdr outbound = { .msg_iov = &vector, .msg_iovlen = 1, .msg_control = &tx };
    const struct in_pktinfo info = { .ipi_ifindex = 1, .ipi_spec_dst = local.sin_addr };
    const int ttl = 47;
    const unsigned char tos = 16;
    append(&outbound, IP_PKTINFO, &info, sizeof info);
    append(&outbound, IP_TTL, &ttl, sizeof ttl);
    append(&outbound, IP_TOS, &tos, sizeof tos);
    invalid(fd, &outbound);
    struct timespec before, after;
    CHECK(!clock_gettime(CLOCK_REALTIME, &before));
    CHECK(sendmsg(fd, &outbound, 0) == 8);
    int setting = -1;
    length = sizeof setting;
    CHECK(getsockopt(fd, IPPROTO_IP, IP_TTL, &setting, &length) == 0 && setting == 69);
    CHECK(getsockopt(fd, IPPROTO_IP, IP_TOS, &setting, &length) == 0 && setting == 8);

    char payload[8] = {0};
    struct iovec destination = { payload, sizeof payload };
    struct msghdr msg = { .msg_iov = &destination, .msg_iovlen = 1,
        .msg_control = &rx, .msg_controllen = sizeof rx };
    CHECK(recvmsg(fd, &msg, MSG_PEEK) == 8);
    struct timespec arrived = inspect(&msg, &local);
    CHECK(!clock_gettime(CLOCK_REALTIME, &after));
    CHECK(arrived.tv_sec > before.tv_sec || (arrived.tv_sec == before.tv_sec && arrived.tv_nsec >= before.tv_nsec));
    CHECK(arrived.tv_sec < after.tv_sec || (arrived.tv_sec == after.tv_sec && arrived.tv_nsec <= after.tv_nsec));
    CHECK(!memcmp(payload, "controls", 8));
    destination.iov_len = 1;
    msg.msg_controllen = 15;
    CHECK(recvmsg(fd, &msg, MSG_PEEK | MSG_TRUNC) == 8);
    CHECK(msg.msg_flags == (MSG_TRUNC | MSG_CTRUNC) && msg.msg_controllen == 0);
    msg.msg_controllen = 19;
    CHECK(recvmsg(fd, &msg, MSG_PEEK) == 1);
    CHECK(msg.msg_controllen == 19 && rx.align.cmsg_len == 19);
    CHECK(msg.msg_flags == (MSG_TRUNC | MSG_CTRUNC));
    msg.msg_control = (void *)(uintptr_t)1;
    msg.msg_controllen = sizeof rx;
    CHECK(recvmsg(fd, &msg, 0) == -1 && errno == EFAULT);
    msg.msg_control = &rx;
    destination.iov_len = sizeof payload;
    CHECK(recvmsg(fd, &msg, 0) == 8);
    struct timespec retried = inspect(&msg, &local);
    CHECK(retried.tv_sec == arrived.tv_sec && retried.tv_nsec == arrived.tv_nsec);
    CHECK(recvmsg(fd, &msg, MSG_DONTWAIT) == -1 && errno == EAGAIN);
    batches(fd, &outbound, &local);

    option(fd, SOL_SOCKET, SO_TIMESTAMP, 1);
    CHECK(send(fd, "x", 1, 0) == 1);
    msg.msg_controllen = CMSG_SPACE(sizeof(struct timeval));
    CHECK(recvmsg(fd, &msg, 0) == 1 && msg.msg_flags == MSG_CTRUNC);
    CHECK(rx.align.cmsg_type == SCM_TIMESTAMP && rx.align.cmsg_len == CMSG_LEN(sizeof(struct timeval)));
    CHECK(shutdown(fd, SHUT_RD) == 0);
    CHECK(recvmsg(fd, &msg, 0) == 0 && !msg.msg_controllen && !msg.msg_flags);
    CHECK(close(fd) == 0);
    puts("musl UDP controls passed");
    return 0;
}

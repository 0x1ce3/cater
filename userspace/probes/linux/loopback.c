/* IPv4 loopback integration probes for static and dynamic musl.
 * Each probe owns all its descriptors and uses deterministic local peers. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "loopback line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#define SA(addr) ((struct sockaddr *)&(addr))
#define ALIAS 0x7f010203u

static struct sockaddr_in endpoint(unsigned ip, unsigned port) {
    return (struct sockaddr_in) {
        .sin_family = AF_INET,
        .sin_port = htons(port),
        .sin_addr.s_addr = htonl(ip),
    };
}

static int open_socket(int type) {
    int fd = socket(AF_INET, type | SOCK_CLOEXEC, 0);
    CHECK(fd >= 0);
    struct timeval timeout = { .tv_sec = 3 };
    CHECK(!setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout));
    return fd;
}

static struct sockaddr_in name_of(int fd, int peer) {
    struct sockaddr_in addr;
    socklen_t len = sizeof addr;
    CHECK(!(peer ? getpeername(fd, SA(addr), &len) : getsockname(fd, SA(addr), &len)));
    CHECK(len == sizeof addr && addr.sin_family == AF_INET);
    return addr;
}

static void same(struct sockaddr_in a, struct sockaddr_in b) {
    CHECK(a.sin_family == b.sin_family && a.sin_port == b.sin_port);
    CHECK(a.sin_addr.s_addr == b.sin_addr.s_addr);
}

static struct sockaddr_in assign(int fd, unsigned ip, unsigned port) {
    struct sockaddr_in addr = endpoint(ip, port);
    CHECK(!bind(fd, SA(addr), sizeof addr));
    struct sockaddr_in result = name_of(fd, 0);
    CHECK(result.sin_addr.s_addr == addr.sin_addr.s_addr);
    CHECK(result.sin_port && (!port || result.sin_port == addr.sin_port));
    return result;
}

static int pending_error(int fd) {
    int error = -1;
    socklen_t len = sizeof error;
    CHECK(!getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len));
    CHECK(len == sizeof error);
    return error;
}

static void ready(int fd, short events) {
    struct pollfd pollfd = { fd, events, 0 };
    CHECK(poll(&pollfd, 1, 2000) == 1);
    CHECK((pollfd.revents & events) == events);
}

int test_loopback_udp(void) {
    const struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_DGRAM };
    struct addrinfo *results = NULL;
    CHECK(getaddrinfo("localhost", "12345", &hints, &results) == 0);
    CHECK(results && results->ai_addrlen == sizeof(struct sockaddr_in));
    same(*(struct sockaddr_in *)results->ai_addr, endpoint(INADDR_LOOPBACK, 12345));
    freeaddrinfo(results);

    int rx = open_socket(SOCK_DGRAM);
    int tx = open_socket(SOCK_DGRAM);
    int other = open_socket(SOCK_DGRAM);
    struct sockaddr_in first = assign(rx, ALIAS, 0);
    struct sockaddr_in second = assign(other, INADDR_LOOPBACK, ntohs(first.sin_port));
    struct sockaddr_in any = endpoint(INADDR_ANY, ntohs(first.sin_port));
    FAILS(bind(tx, SA(any), sizeof any), EADDRINUSE);
    CHECK(!connect(tx, SA(first), sizeof first));
    struct sockaddr_in source = name_of(tx, 0);
    CHECK(source.sin_addr.s_addr == htonl(INADDR_LOOPBACK) && source.sin_port);
    same(name_of(tx, 1), first);
    CHECK(send(tx, "one", 3, 0) == 3);
    CHECK(sendto(tx, "two", 3, 0, SA(second), sizeof second) == 3);
    char data[16];
    struct sockaddr_in from;
    socklen_t len = sizeof from;
    CHECK(recvfrom(rx, data, sizeof data, 0, SA(from), &len) == 3);
    same(from, source);
    CHECK(!memcmp(data, "one", 3));
    CHECK(recv(other, data, sizeof data, 0) == 3 && !memcmp(data, "two", 3));
    CHECK(sendto(rx, "", 0, 0, SA(source), sizeof source) == 0);
    ready(tx, POLLIN);
    CHECK(recv(tx, data, sizeof data, MSG_PEEK) == 0);
    CHECK(recv(tx, data, sizeof data, 0) == 0);
    FAILS(recv(tx, data, sizeof data, MSG_DONTWAIT), EAGAIN);
    CHECK(!close(rx));
    CHECK(send(tx, "lost", 4, 0) == 4);
    ready(tx, POLLERR);
    CHECK(pending_error(tx) == ECONNREFUSED);
    CHECK(pending_error(tx) == 0);
    CHECK(send(tx, "lost", 4, 0) == 4);
    FAILS(recv(tx, data, sizeof data, 0), ECONNREFUSED);
    CHECK(!close(tx) && !close(other));
    puts("loopback UDP passed");
    return 0;
}

int test_loopback_tcp(void) {
    int first = open_socket(SOCK_STREAM);
    int second = open_socket(SOCK_STREAM);
    struct sockaddr_in server = assign(first, ALIAS, 0);
    struct sockaddr_in other = assign(second, INADDR_LOOPBACK, ntohs(server.sin_port));
    CHECK(!listen(first, 2) && !listen(second, 2));

    int tx = open_socket(SOCK_STREAM | SOCK_NONBLOCK);
    struct sockaddr_in local = assign(tx, ALIAS + 1, 0);
    FAILS(connect(tx, SA(server), sizeof server), EINPROGRESS);
    ready(tx, POLLOUT);
    CHECK(pending_error(tx) == 0);
    same(name_of(tx, 0), local);
    same(name_of(tx, 1), server);
    ready(first, POLLIN);
    struct pollfd inactive = { second, POLLIN, 0 };
    CHECK(!poll(&inactive, 1, 0));

    struct sockaddr_in remote;
    socklen_t len = sizeof remote;
    int rx = accept4(first, SA(remote), &len, SOCK_CLOEXEC);
    CHECK(rx >= 0 && len == sizeof remote);
    same(remote, local);
    same(name_of(rx, 0), server);
    same(name_of(rx, 1), local);
    CHECK(!close(first));
    CHECK(send(tx, "abc", 3, 0) == 3 && !shutdown(tx, SHUT_WR));
    char bytes[8];
    ready(rx, POLLIN | POLLRDHUP);
    CHECK(recv(rx, bytes, sizeof bytes, MSG_PEEK) == 3 && !memcmp(bytes, "abc", 3));
    CHECK(read(rx, bytes, sizeof bytes) == 3);
    CHECK(read(rx, bytes, sizeof bytes) == 0);
    CHECK(write(rx, "tail", 4) == 4);
    CHECK(!shutdown(rx, SHUT_WR));
    CHECK(read(tx, bytes, sizeof bytes) == 4 && !memcmp(bytes, "tail", 4));
    CHECK(read(tx, bytes, sizeof bytes) == 0);
    CHECK(!close(rx) && !close(tx));

    tx = open_socket(SOCK_STREAM);
    FAILS(connect(tx, SA(server), sizeof server), ECONNREFUSED);
    CHECK(!connect(tx, SA(other), sizeof other));
    rx = accept(second, NULL, NULL);
    CHECK(rx >= 0);
    same(name_of(rx, 0), other);
    CHECK(write(tx, "unread", 6) == 6);
    CHECK(!close(rx));
    ready(tx, POLLERR);
    CHECK(pending_error(tx) == ECONNRESET);
    CHECK(!close(tx) && !close(second));

    tx = open_socket(SOCK_STREAM | SOCK_NONBLOCK);
    FAILS(connect(tx, SA(server), sizeof server), EINPROGRESS);
    ready(tx, POLLERR | POLLOUT);
    CHECK(pending_error(tx) == ECONNREFUSED);
    CHECK(!pending_error(tx));
    CHECK(!close(tx));
    puts("loopback TCP passed");
    return 0;
}

static ssize_t send_from(int fd, struct sockaddr_in dest, int index, unsigned source) {
    union { struct cmsghdr header; char bytes[CMSG_SPACE(sizeof(struct in_pktinfo))]; } control;
    struct iovec vector = { "ping", 4 };
    struct msghdr msg = {
        .msg_name = &dest, .msg_namelen = sizeof dest,
        .msg_iov = &vector, .msg_iovlen = 1,
        .msg_control = &control, .msg_controllen = sizeof control,
    };
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    *header = (struct cmsghdr) {
        .cmsg_level = IPPROTO_IP, .cmsg_type = IP_PKTINFO,
        .cmsg_len = CMSG_LEN(sizeof(struct in_pktinfo)),
    };
    struct in_pktinfo info = { .ipi_ifindex = index, .ipi_spec_dst.s_addr = htonl(source) };
    memcpy(CMSG_DATA(header), &info, sizeof info);
    return sendmsg(fd, &msg, MSG_DONTWAIT);
}

int test_loopback_controls(void) {
    int tx = open_socket(SOCK_DGRAM);
    int rx = open_socket(SOCK_DGRAM);
    struct sockaddr_in dest = assign(rx, ALIAS, 0);
    const int one = 1;
    CHECK(!setsockopt(rx, IPPROTO_IP, IP_PKTINFO, &one, sizeof one));
    CHECK(!setsockopt(rx, SOL_SOCKET, SO_RXQ_OVFL, &one, sizeof one));
    FAILS(send_from(tx, dest, 1, 0), ENODEV);
    FAILS(send_from(tx, dest, 2, 0xcb007101), EADDRNOTAVAIL);
    FAILS(send_from(tx, dest, 5, INADDR_LOOPBACK), ENODEV);
    CHECK(send_from(tx, dest, 2, ALIAS + 1) == 4);
    union { struct cmsghdr header; char bytes[128]; } control;
    char buf[32];
    struct iovec vector = { buf, sizeof buf };
    struct sockaddr_in from;
    struct msghdr msg = {
        .msg_name = &from, .msg_namelen = sizeof from,
        .msg_iov = &vector, .msg_iovlen = 1,
        .msg_control = &control, .msg_controllen = sizeof control,
    };
    CHECK(recvmsg(rx, &msg, 0) == 4 && !msg.msg_flags);
    CHECK(!memcmp(buf, "ping", 4));
    CHECK(from.sin_addr.s_addr == htonl(ALIAS + 1) && from.sin_port == name_of(tx, 0).sin_port);
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    CHECK(header && header->cmsg_level == IPPROTO_IP && header->cmsg_type == IP_PKTINFO);
    struct in_pktinfo info;
    CHECK(header->cmsg_len == CMSG_LEN(sizeof info));
    memcpy(&info, CMSG_DATA(header), sizeof info);
    CHECK(info.ipi_ifindex == 2 && info.ipi_spec_dst.s_addr == dest.sin_addr.s_addr);
    CHECK(info.ipi_addr.s_addr == dest.sin_addr.s_addr);
    CHECK(name_of(tx, 0).sin_addr.s_addr == 0);
    CHECK(!connect(tx, SA(dest), sizeof dest));
    for (int i = 0; i < 7; ++i) CHECK(send(tx, &i, sizeof i, 0) == sizeof i);
    CHECK(!pending_error(tx));
    for (int i = 0; i < 4; ++i) {
        int value = -1;
        CHECK(recv(rx, &value, sizeof value, MSG_DONTWAIT) == sizeof value && value == i);
    }
    CHECK(send(tx, "x", 1, 0) == 1);
    msg.msg_controllen = sizeof control;
    CHECK(recvmsg(rx, &msg, 0) == 1 && buf[0] == 'x');
    header = CMSG_FIRSTHDR(&msg);
    CHECK(header && header->cmsg_level == SOL_SOCKET && header->cmsg_type == SO_RXQ_OVFL);
    unsigned missed = 0;
    memcpy(&missed, CMSG_DATA(header), sizeof missed);
    CHECK(missed == 3);
    CHECK(!close(rx) && !close(tx));
    puts("loopback controls passed");
    return 0;
}

int test_loopback_pressure(void) {
    int listener = open_socket(SOCK_STREAM);
    struct sockaddr_in dest = assign(listener, INADDR_LOOPBACK, 0);
    CHECK(!listen(listener, 1));
    int tx = open_socket(SOCK_STREAM | SOCK_NONBLOCK);
    FAILS(connect(tx, SA(dest), sizeof dest), EINPROGRESS);
    int next = open_socket(SOCK_STREAM | SOCK_NONBLOCK);
    FAILS(connect(next, SA(dest), sizeof dest), EINPROGRESS);
    struct pollfd not_yet = { next, POLLOUT, 0 };
    CHECK(!poll(&not_yet, 1, 0));
    int rx = accept(listener, NULL, NULL);
    CHECK(rx >= 0);
    same(name_of(rx, 1), name_of(tx, 0));
    int events = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event event = { .events = EPOLLOUT, .data.u64 = 100 };
    CHECK(events >= 0 && !epoll_ctl(events, EPOLL_CTL_ADD, next, &event));
    CHECK(epoll_wait(events, &event, 1, 3000) == 1 && event.data.u64 == 100);
    CHECK((event.events & EPOLLOUT) && !pending_error(next));
    CHECK(!epoll_ctl(events, EPOLL_CTL_DEL, next, NULL));
    CHECK(!close(listener));
    ready(next, POLLERR);
    CHECK(pending_error(next) == ECONNRESET);
    CHECK(!close(next));

    char bytes[2048];
    memset(bytes, 0xa5, sizeof bytes);
    size_t bytes_written = 0;
    for (;;) {
        ssize_t n = write(tx, bytes, sizeof bytes);
        if (n < 0) {
            CHECK(errno == EAGAIN);
            break;
        }
        CHECK(n > 0);
        bytes_written += n;
        CHECK(bytes_written <= 1024 * 1024);
    }
    CHECK(bytes_written >= 4096);
    event = (struct epoll_event) { .events = EPOLLOUT, .data.u64 = 200 };
    CHECK(!epoll_ctl(events, EPOLL_CTL_ADD, tx, &event));
    CHECK(!epoll_wait(events, &event, 1, 0));
    CHECK(read(rx, bytes, sizeof bytes) == sizeof bytes);
    CHECK(epoll_wait(events, &event, 1, 2000) == 1 && event.data.u64 == 200);
    CHECK(event.events & EPOLLOUT);
    CHECK(write(tx, bytes, sizeof bytes) == sizeof bytes);
    CHECK(!shutdown(tx, SHUT_WR));
    size_t received = 0;
    for (;;) {
        ssize_t n = read(rx, bytes, sizeof bytes);
        CHECK(n >= 0);
        if (!n) break;
        for (ssize_t i = 0; i < n; ++i) CHECK((unsigned char)bytes[i] == 0xa5);
        received += n;
    }
    CHECK(received == bytes_written);
    CHECK(!close(events) && !close(tx) && !close(rx));
    puts("loopback pressure passed");
    return 0;
}

enum { clients = 4, transfer = 49157 };

struct job {
    struct sockaddr_in dest;
    pthread_barrier_t *start;
    unsigned id;
};

static unsigned char value_at(unsigned id, size_t offset) {
    return (unsigned char)(id * 61u + offset * 17u + offset / 503u);
}

static void *sender(void *opaque) {
    const struct job *job = opaque;
    int fd = open_socket(SOCK_STREAM);
    struct sockaddr_in target = job->dest;
    int ret = pthread_barrier_wait(job->start);
    CHECK(!ret || ret == PTHREAD_BARRIER_SERIAL_THREAD);
    CHECK(!connect(fd, SA(target), sizeof target));
    unsigned char data[3079];
    size_t written = 0;
    while (written < transfer) {
        size_t count = transfer - written;
        if (count > sizeof data) count = sizeof data;
        for (size_t i = 0; i < count; ++i) data[i] = value_at(job->id, written + i);
        ssize_t n = write(fd, data, count);
        CHECK(n > 0);
        written += n;
    }
    CHECK(!shutdown(fd, SHUT_WR));
    CHECK(read(fd, data, sizeof data) == 1 && data[0] == job->id);
    CHECK(read(fd, data, sizeof data) == 0);
    CHECK(!close(fd));
    return NULL;
}

int test_loopback_race(void) {
    int listener = open_socket(SOCK_STREAM);
    struct sockaddr_in dest = assign(listener, INADDR_ANY, 0);
    CHECK(!listen(listener, clients));
    pthread_barrier_t start;
    CHECK(!pthread_barrier_init(&start, NULL, clients));
    struct job jobs[clients];
    pthread_t threads[clients];
    for (unsigned i = 0; i < clients; ++i) {
        jobs[i] = (struct job){ .dest = endpoint(ALIAS + i, ntohs(dest.sin_port)), .start = &start, .id = i };
        CHECK(!pthread_create(&threads[i], NULL, sender, &jobs[i]));
    }

    int sockets[clients];
    unsigned seen = 0;
    for (unsigned i = 0; i < clients; ++i) {
        int fd = accept(listener, NULL, NULL);
        CHECK(fd >= 0);
        struct sockaddr_in local = name_of(fd, 0);
        unsigned id = ntohl(local.sin_addr.s_addr) - ALIAS;
        CHECK(id < clients && !(seen & (1u << id)));
        same(local, jobs[id].dest);
        CHECK(name_of(fd, 1).sin_addr.s_addr == htonl(INADDR_LOOPBACK));
        sockets[id] = fd;
        seen |= 1u << id;
    }
    CHECK(!close(listener) && seen == (1u << clients) - 1);
    for (unsigned i = 0; i < clients; ++i) {
        unsigned char data[2053];
        size_t received = 0;
        for (;;) {
            ssize_t n = read(sockets[i], data, sizeof data);
            CHECK(n >= 0);
            if (n == 0) break;
            for (ssize_t j = 0; j < n; ++j) CHECK(data[j] == value_at(i, received + j));
            received += n;
        }
        CHECK(received == transfer);
        data[0] = i;
        CHECK(write(sockets[i], data, 1) == 1);
        CHECK(!shutdown(sockets[i], SHUT_WR));
        CHECK(!close(sockets[i]));
    }
    for (unsigned i = 0; i < clients; ++i) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!pthread_barrier_destroy(&start));
    puts("loopback race passed");
    return 0;
}

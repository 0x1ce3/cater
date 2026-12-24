/* Read-only routing socket acceptance using Linux UAPI structures. Each
 * caller owns its buffers. Socket aliases retain the same queue and ID. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <limits.h>
#include <linux/rtnetlink.h>
#include <net/if.h>
#include <netpacket/packet.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "netlink line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#define SA(addr) ((struct sockaddr *)&(addr))
#define ARRAY_LEN(a) (sizeof(a) / sizeof((a)[0]))

static const struct sockaddr_nl kernel = { .nl_family = AF_NETLINK };

static struct sockaddr_nl name_of(int fd, int peer) {
    struct sockaddr_nl name;
    memset(&name, 0xa5, sizeof name);
    socklen_t len = sizeof name;
    int rc = peer ? getpeername(fd, SA(name), &len) : getsockname(fd, SA(name), &len);
    CHECK(rc == 0 && len == sizeof name && name.nl_family == AF_NETLINK);
    CHECK(!name.nl_pad && !name.nl_groups);
    return name;
}

static int open_route(int kind) {
    int fd = socket(AF_NETLINK, kind | SOCK_CLOEXEC, NETLINK_ROUTE);
    CHECK(fd >= 0 && fcntl(fd, F_GETFD) == FD_CLOEXEC);
    struct timeval timeout = { .tv_sec = 2 };
    CHECK(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout) == 0);
    return fd;
}

static int option(int fd, int key) {
    int value = -1;
    socklen_t len = sizeof value;
    CHECK(getsockopt(fd, SOL_SOCKET, key, &value, &len) == 0 && len == sizeof value);
    return value;
}

static void libc_interfaces(void) {
    struct if_nameindex *names = if_nameindex();
    CHECK(names != NULL);
    unsigned mask = 0;
    size_t i = 0;
    for (; names[i].if_index; ++i) {
        unsigned index = names[i].if_index;
        CHECK(index <= 5 && names[i].if_name && !(mask & (1u << index)));
        mask |= 1u << index;
        CHECK(if_nametoindex(names[i].if_name) == index);
        char text[IF_NAMESIZE];
        CHECK(if_indextoname(index, text) && !strcmp(text, names[i].if_name));
    }
    CHECK(!names[i].if_name && (mask & (1u << 2)));
    if_freenameindex(names);

    struct ifaddrs *list = NULL;
    CHECK(getifaddrs(&list) == 0 && list);
    unsigned links = 0, v4 = 0, v6 = 0;
    for (struct ifaddrs *a = list; a; a = a->ifa_next) {
        CHECK(a->ifa_name && a->ifa_addr && (a->ifa_flags & IFF_UP));
        unsigned index = if_nametoindex(a->ifa_name);
        CHECK(index && index <= 5 && (mask & (1u << index)));
        int lo = index == 2;
        CHECK(!!(a->ifa_flags & IFF_LOOPBACK) == lo);
        if (a->ifa_addr->sa_family == AF_PACKET) {
            const struct sockaddr_ll *ll = (void *)a->ifa_addr;
            CHECK(ll->sll_ifindex == (int)index && ll->sll_halen == 6);
            CHECK(ll->sll_hatype == (lo ? 772 : 1));
            CHECK(!(links & (1u << index)) && a->ifa_data);
            if (!lo) CHECK(ll->sll_addr[0] == 0x52 && ll->sll_addr[1] == 0x54);
            links |= 1u << index;
        } else if (a->ifa_addr->sa_family == AF_INET) {
            const struct sockaddr_in *addr = (void *)a->ifa_addr;
            const struct sockaddr_in *netmask = (void *)a->ifa_netmask;
            CHECK(netmask && netmask->sin_family == AF_INET && addr->sin_addr.s_addr);
            CHECK(!(v4 & (1u << index)));
            v4 |= 1u << index;
            if (lo) {
                CHECK(ntohl(addr->sin_addr.s_addr) == INADDR_LOOPBACK);
                CHECK(ntohl(netmask->sin_addr.s_addr) == 0xff000000);
            } else {
                const struct sockaddr_in *brd = (void *)a->ifa_broadaddr;
                CHECK(brd && brd->sin_addr.s_addr == (addr->sin_addr.s_addr | ~netmask->sin_addr.s_addr));
            }
        } else {
            const struct sockaddr_in6 *addr = (void *)a->ifa_addr;
            CHECK(addr->sin6_family == AF_INET6 && a->ifa_netmask);
            if (lo) CHECK(IN6_IS_ADDR_LOOPBACK(&addr->sin6_addr));
            CHECK(addr->sin6_scope_id == (IN6_IS_ADDR_LINKLOCAL(&addr->sin6_addr) ? index : 0));
            v6 |= 1u << index;
        }
    }
    CHECK(links == mask && (v4 & (1u << 2)) && (v6 & (1u << 2)));
    if (mask & (1u << 3)) CHECK(mask == v4 && mask == v6);
    freeifaddrs(list);
}

int test_netlink_interfaces(void) {
    libc_interfaces();
    puts("netlink interfaces passed");
    return 0;
}

int test_netlink_socket(void) {
    _Static_assert(sizeof(struct sockaddr_nl) == 12 && sizeof(struct nlmsghdr) == 16, "netlink header ABI");
    _Static_assert(sizeof(struct ifinfomsg) == 16 && sizeof(struct ifaddrmsg) == 8, "netlink address ABI");
    _Static_assert(sizeof(struct rtmsg) == 12 && sizeof(struct ndmsg) == 12, "netlink route ABI");
    FAILS(socket(AF_NETLINK, SOCK_STREAM, NETLINK_ROUTE), ESOCKTNOSUPPORT);
    FAILS(socket(AF_NETLINK, SOCK_RAW, NETLINK_USERSOCK), EPROTONOSUPPORT);
    int fd = open_route(SOCK_RAW | SOCK_NONBLOCK), other = open_route(SOCK_DGRAM);
    CHECK(option(fd, SO_DOMAIN) == AF_NETLINK && option(fd, SO_TYPE) == SOCK_RAW);
    CHECK(option(other, SO_TYPE) == SOCK_DGRAM && option(fd, SO_PROTOCOL) == NETLINK_ROUTE);
    CHECK(option(fd, SO_ERROR) == 0 && option(fd, SO_ACCEPTCONN) == 0);
    CHECK(fcntl(fd, F_GETFL) & O_NONBLOCK);
    CHECK(!name_of(fd, 0).nl_pid && !name_of(fd, 1).nl_pid);
    char buf[16];
    FAILS(read(fd, buf, sizeof buf), EAGAIN);
    struct sockaddr_nl name = kernel;
    FAILS(bind(fd, SA(name), sizeof name - 1), EINVAL);
    name.nl_family = AF_INET;
    FAILS(bind(fd, SA(name), sizeof name), EAFNOSUPPORT);
    name = kernel;
    name.nl_groups = RTMGRP_LINK;
    FAILS(bind(fd, SA(name), sizeof name), EPERM);
    CHECK(!bind(fd, SA(kernel), sizeof kernel));
    name = name_of(fd, 0);
    CHECK(name.nl_pid == (unsigned)getpid());
    FAILS(bind(other, SA(name), sizeof name), EADDRINUSE);
    FAILS(connect(other, SA(name), sizeof name), ECONNREFUSED);
    CHECK(!connect(other, SA(kernel), sizeof kernel));
    CHECK(name_of(other, 0).nl_pid && name_of(other, 0).nl_pid != name.nl_pid);
    FAILS(listen(fd, 1), EOPNOTSUPP);
    FAILS(accept(fd, NULL, NULL), EOPNOTSUPP);
    FAILS(shutdown(fd, SHUT_RDWR), EOPNOTSUPP);
    int alias = dup(fd);
    CHECK(alias >= 0 && !close(fd));
    CHECK(name_of(alias, 0).nl_pid == name.nl_pid);
    name.nl_pid++;
    FAILS(bind(alias, SA(name), sizeof name), EINVAL);
    --name.nl_pid;
    CHECK(!close(alias) && !close(other));
    fd = open_route(SOCK_DGRAM);
    CHECK(!bind(fd, SA(name), sizeof name));
    CHECK(!close(fd));
    puts("netlink socket passed");
    return 0;
}

struct dump_request {
    struct nlmsghdr h;
    struct rtgenmsg query;
    unsigned char pad[3];
};

static struct dump_request make_query(unsigned type, unsigned family, unsigned seq) {
    struct dump_request request = {
        .h = { .nlmsg_len = NLMSG_LENGTH(1), .nlmsg_type = type,
               .nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP, .nlmsg_seq = seq },
        .query = { .rtgen_family = family },
    };
    return request;
}

static void issue_dump(int fd, unsigned type, unsigned family, unsigned seq) {
    struct dump_request request = make_query(type, family, seq);
    struct iovec split[2] = {{&request.h, sizeof request.h}, {&request.query, 1}};
    struct msghdr msg = {
        .msg_name = (void *)&kernel, .msg_namelen = sizeof kernel,
        .msg_iov = split, .msg_iovlen = 2,
    };
    CHECK(sendmsg(fd, &msg, 0) == (ssize_t)request.h.nlmsg_len);
}

union packet {
    struct nlmsghdr h;
    unsigned char bytes[2048];
};

static int receive_dump(int fd, unsigned seq, unsigned type, unsigned family) {
    const unsigned port = name_of(fd, 0).nl_pid;
    int count = 0;
    for (int part = 0; part < 16; ++part) {
        union packet reply;
        struct sockaddr_nl sender;
        socklen_t len = sizeof sender;
        ssize_t n = recvfrom(fd, &reply, sizeof reply, 0, SA(sender), &len);
        CHECK(n >= (ssize_t)NLMSG_HDRLEN && !(n & 3));
        CHECK(len == sizeof sender && !memcmp(&sender, &kernel, sizeof sender));
        unsigned remaining = (unsigned)n;
        struct nlmsghdr *h = &reply.h;
        for (; NLMSG_OK(h, remaining); h = NLMSG_NEXT(h, remaining)) {
            CHECK(h->nlmsg_pid == port && h->nlmsg_seq == seq && h->nlmsg_flags == NLM_F_MULTI);
            if (h->nlmsg_type == NLMSG_DONE) {
                CHECK(h->nlmsg_len == NLMSG_LENGTH(sizeof(int)) && !*(int *)NLMSG_DATA(h));
                CHECK(remaining == h->nlmsg_len);
                return count;
            }
            CHECK(h->nlmsg_type == type && h->nlmsg_len > NLMSG_HDRLEN);
            if (family) CHECK(*(unsigned char *)NLMSG_DATA(h) == family);
            count++;
        }
        CHECK(remaining == 0);
    }
    CHECK(0);
    return -1;
}

static void check_batches(int fd) {
    struct nlmsghdr ack[3];
    struct iovec vectors[3];
    struct mmsghdr batch[3] = {0};
    for (unsigned i = 0; i < ARRAY_LEN(ack); ++i) {
        ack[i] = (struct nlmsghdr){
            .nlmsg_len = sizeof ack[i], .nlmsg_type = NLMSG_NOOP,
            .nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK, .nlmsg_seq = 110 + i,
        };
        vectors[i] = (struct iovec){ &ack[i], sizeof ack[i] };
        batch[i].msg_hdr.msg_iov = &vectors[i];
        batch[i].msg_hdr.msg_iovlen = 1;
    }
    /* A failing tail must neither send the third request nor consume a
     * reply whose destination cannot be written. */
    vectors[2].iov_len = 1;
    CHECK(sendmmsg(fd, batch, 3, 0) == 2);
    CHECK(batch[0].msg_len == sizeof ack[0] && batch[1].msg_len == sizeof ack[1] && !batch[2].msg_len);
    struct {
        struct nlmsghdr h;
        struct nlmsgerr result;
    } replies[2];
    vectors[0] = (struct iovec){ &replies[0], sizeof replies[0] };
    vectors[1] = (struct iovec){ (void *)(uintptr_t)1, sizeof replies[1] };
    CHECK(recvmmsg(fd, batch, 2, MSG_DONTWAIT, NULL) == 1);
    vectors[1].iov_base = &replies[1];
    CHECK(recvmmsg(fd, batch + 1, 2, MSG_WAITFORONE, NULL) == 1);
    for (unsigned i = 0; i < ARRAY_LEN(replies); ++i) {
        CHECK(batch[i].msg_len == sizeof replies[i]);
        CHECK(replies[i].h.nlmsg_type == NLMSG_ERROR && replies[i].h.nlmsg_seq == ack[i].nlmsg_seq);
        CHECK(replies[i].result.error == 0 && !memcmp(&replies[i].result.msg, &ack[i], sizeof ack[i]));
    }
    FAILS(recv(fd, replies, sizeof replies, MSG_DONTWAIT), EAGAIN);
}

int test_netlink_dump(void) {
    int fd = open_route(SOCK_RAW), alias = dup(fd);
    CHECK(alias >= 0 && !(fcntl(alias, F_GETFD) & FD_CLOEXEC));
    struct pollfd pfd = { .fd = alias, .events = POLLIN | POLLOUT };
    CHECK(poll(&pfd, 1, 0) == 1 && pfd.revents == POLLOUT);
    issue_dump(fd, RTM_GETLINK, AF_UNSPEC, 101);
    CHECK(name_of(alias, 0).nl_pid != 0);
    CHECK(poll(&pfd, 1, 0) == 1 && pfd.revents == (POLLIN | POLLOUT));
    struct nlmsghdr prefix;
    struct iovec vector = {&prefix, sizeof prefix};
    struct msghdr msg = { .msg_iov = &vector, .msg_iovlen = 1 };
    int length = recvmsg(alias, &msg, MSG_PEEK | MSG_TRUNC);
    CHECK(length > (int)sizeof prefix && msg.msg_flags == MSG_TRUNC);
    CHECK(prefix.nlmsg_type == RTM_NEWLINK && prefix.nlmsg_seq == 101);
    CHECK(recv(fd, NULL, 0, MSG_PEEK | MSG_TRUNC) == length);
    msg.msg_name = (void *)(uintptr_t)1;
    msg.msg_namelen = sizeof kernel;
    FAILS(recvmsg(alias, &msg, 0), EFAULT);
    CHECK(recv(fd, NULL, 0, MSG_PEEK | MSG_TRUNC) == length);
    FAILS(recv(alias, (void *)(uintptr_t)1, 8, 0), EFAULT);
    int links = receive_dump(alias, 101, RTM_NEWLINK, 0);
    CHECK(links >= 1 && links <= 5);
    FAILS(recv(fd, &prefix, sizeof prefix, MSG_DONTWAIT), EAGAIN);

    struct dump_request requests[] = {
        make_query(RTM_GETADDR, AF_INET, 103),
        make_query(RTM_GETROUTE, AF_INET6, 104),
    };
    CHECK(write(fd, requests, sizeof requests) == (ssize_t)sizeof requests);
    CHECK(receive_dump(alias, 103, RTM_NEWADDR, AF_INET) >= 1);
    CHECK(receive_dump(fd, 104, RTM_NEWROUTE, AF_INET6) >= 1);
    issue_dump(fd, RTM_GETNEIGH, AF_UNSPEC, 105);
    CHECK(receive_dump(fd, 105, RTM_NEWNEIGH, 0) >= 0);

    issue_dump(fd, RTM_GETLINK, AF_UNSPEC, 106);
    CHECK(recv(fd, &prefix, sizeof prefix, MSG_TRUNC) == length);
    CHECK(prefix.nlmsg_seq == 106);
    CHECK(receive_dump(alias, 106, RTM_NEWLINK, 0) < links);
    check_batches(alias);
    CHECK(!close(alias) && !close(fd));
    puts("netlink dump passed");
    return 0;
}

static void check_error(int fd, void *request, int code) {
    struct nlmsghdr *h = request;
    union packet reply;
    CHECK(send(fd, request, h->nlmsg_len, 0) == (ssize_t)h->nlmsg_len);
    ssize_t n = read(fd, &reply, sizeof reply);
    CHECK(n >= (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)));
    CHECK(reply.h.nlmsg_type == NLMSG_ERROR && reply.h.nlmsg_seq == h->nlmsg_seq);
    CHECK(reply.h.nlmsg_pid == name_of(fd, 0).nl_pid);
    struct nlmsgerr *error = NLMSG_DATA(&reply.h);
    CHECK(error->error == -code && !memcmp(&error->msg, request, code ? h->nlmsg_len : sizeof(*h)));
}

struct link_request {
    struct nlmsghdr h;
    struct ifinfomsg link;
    struct rtattr attr;
    char name[IFNAMSIZ];
};

int test_netlink_errors(void) {
    int fd = open_route(SOCK_DGRAM);
    struct dump_request query = make_query(RTM_GETLINK, AF_UNSPEC, 200);
    FAILS(send(fd, &query, sizeof query.h - 1, 0), EINVAL);
    FAILS(send(fd, &query, sizeof query.h, 0), EINVAL);
    FAILS(send(fd, &query, 0, 0), EINVAL);
    unsigned char oversized[1025] = {0};
    FAILS(send(fd, oversized, sizeof oversized, 0), EMSGSIZE);
    struct sockaddr_nl target = kernel;
    target.nl_pid = name_of(fd, 0).nl_pid;
    FAILS(sendto(fd, &query, sizeof query, 0, SA(target), sizeof target), ECONNREFUSED);
    target = kernel;
    target.nl_groups = 1;
    FAILS(sendto(fd, &query, sizeof query, 0, SA(target), sizeof target), EPERM);
    FAILS(sendto(fd, &query, sizeof query, 0, SA(kernel), 1), EINVAL);
    FAILS(sendto(fd, &query, sizeof query, 0, (void *)(uintptr_t)1, sizeof kernel), EFAULT);
    struct dump_request bad[] = {query, query};
    bad[1].h.nlmsg_len = 0;
    FAILS(write(fd, bad, sizeof bad), EINVAL);
    FAILS(recv(fd, &query, sizeof query, MSG_DONTWAIT), EAGAIN);
    query.h.nlmsg_type = RTM_SETLINK;
    check_error(fd, &query, EPERM);
    query.h.nlmsg_type = RTM_DELROUTE;
    check_error(fd, &query, EPERM);
    query.h.nlmsg_type = 0xffff;
    check_error(fd, &query, EOPNOTSUPP);
    query.h.nlmsg_type = RTM_GETADDR;
    query.query.rtgen_family = AF_UNIX;
    check_error(fd, &query, EAFNOSUPPORT);
    query.h.nlmsg_type = RTM_GETLINK;
    query.h.nlmsg_flags = NLM_F_REQUEST;
    check_error(fd, &query, EINVAL);
    query.h.nlmsg_type = NLMSG_NOOP;
    query.h.nlmsg_flags |= NLM_F_ACK;
    check_error(fd, &query, 0);
    struct link_request req = {
        .h = { .nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg)), .nlmsg_type = RTM_GETLINK,
               .nlmsg_flags = NLM_F_REQUEST, .nlmsg_seq = 201 },
        .link = { .ifi_index = 99 },
    };
    check_error(fd, &req, ENODEV);
    req.link.ifi_index = 0;
    req.attr.rta_type = IFLA_IFNAME;
    req.h.nlmsg_len += RTA_LENGTH(3);
    req.attr.rta_len = 2;
    check_error(fd, &req, EINVAL);
    req.attr.rta_len = RTA_LENGTH(4);
    check_error(fd, &req, EINVAL);
    req.attr.rta_len = RTA_LENGTH(3);
    memcpy(req.name, "bad", 3);
    check_error(fd, &req, EINVAL);
    memcpy(req.name, "lo", 3);
    req.h.nlmsg_flags |= NLM_F_ACK;
    CHECK(send(fd, &req, req.h.nlmsg_len, 0) == (ssize_t)req.h.nlmsg_len);
    union packet packet;
    int n = recv(fd, &packet, sizeof packet, 0);
    CHECK(n > 0 && packet.h.nlmsg_type == RTM_NEWLINK);
    const struct ifinfomsg *info = NLMSG_DATA(&packet.h);
    CHECK(info->ifi_index == 2 && (info->ifi_flags & IFF_LOOPBACK));
    struct nlmsghdr *ack = NLMSG_NEXT(&packet.h, n);
    CHECK(NLMSG_OK(ack, (unsigned)n) && ack->nlmsg_type == NLMSG_ERROR);
    CHECK(!((struct nlmsgerr *)NLMSG_DATA(ack))->error);

    /* An undrained dump counts once, even if it has multiple packets. */
    for (int i = 0; i < 4; ++i) issue_dump(fd, RTM_GETADDR, AF_INET, 210 + i);
    query = make_query(RTM_GETLINK, AF_UNSPEC, 214);
    FAILS(send(fd, &query, sizeof query, MSG_DONTWAIT), ENOBUFS);
    struct pollfd pfd = { .fd = fd, .events = POLLIN | POLLOUT };
    CHECK(poll(&pfd, 1, 0) == 1 && pfd.revents == POLLIN);
    for (int i = 0; i < 4; ++i) CHECK(receive_dump(fd, 210 + i, RTM_NEWADDR, AF_INET) >= 1);
    CHECK(poll(&pfd, 1, 0) == 1 && pfd.revents == POLLOUT);
    issue_dump(fd, RTM_GETLINK, AF_UNSPEC, 215);
    CHECK(!close(fd));
    puts("netlink errors passed");
    return 0;
}

struct worker {
    int fd;
    unsigned seq;
    unsigned port;
    pthread_barrier_t *barrier;
};

static void *enumerate_worker(void *arg) {
    struct worker *w = arg;
    int own = open_route(SOCK_DGRAM);
    CHECK(!bind(own, SA(kernel), sizeof kernel));
    w->port = name_of(own, 0).nl_pid;
    pthread_barrier_wait(w->barrier);
    for (unsigned i = 0; i < 8; ++i) {
        unsigned seq = 500 + w->seq * 8 + i;
        issue_dump(own, RTM_GETLINK, AF_UNSPEC, seq);
        CHECK(receive_dump(own, seq, RTM_NEWLINK, 0) >= 1);
        libc_interfaces();
    }
    CHECK(!close(own));
    return NULL;
}

static void *receive_worker(void *arg) {
    struct worker *w = arg;
    union packet packet;
    pthread_barrier_wait(w->barrier);
    ssize_t amount = recv(w->fd, &packet, sizeof packet, 0);
    CHECK(amount == (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)));
    CHECK(packet.h.nlmsg_type == NLMSG_ERROR && !((struct nlmsgerr *)NLMSG_DATA(&packet.h))->error);
    w->seq = packet.h.nlmsg_seq;
    return NULL;
}

static void send_ack(int fd, unsigned seq) {
    struct nlmsghdr req = {
        .nlmsg_len = NLMSG_HDRLEN, .nlmsg_type = NLMSG_NOOP,
        .nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK, .nlmsg_seq = seq,
    };
    CHECK(write(fd, &req, sizeof req) == (ssize_t)sizeof req);
}

static void *notify_worker(void *arg) {
    struct worker *w = arg;
    usleep(30000);
    send_ack(w->fd, w->seq);
    return NULL;
}

int test_netlink_concurrent(void) {
    int fd = open_route(SOCK_RAW);
    CHECK(!bind(fd, SA(kernel), sizeof kernel));
    unsigned port = name_of(fd, 0).nl_pid;
    pthread_t threads[4];
    struct worker workers[4];
    pthread_barrier_t barrier;
    CHECK(!pthread_barrier_init(&barrier, NULL, ARRAY_LEN(threads) + 1));
    for (unsigned i = 0; i < ARRAY_LEN(threads); ++i) {
        workers[i] = (struct worker){ .fd = fd, .seq = i, .barrier = &barrier };
        CHECK(!pthread_create(&threads[i], NULL, enumerate_worker, &workers[i]));
    }
    pthread_barrier_wait(&barrier);
    for (unsigned i = 0; i < ARRAY_LEN(threads); ++i) {
        CHECK(!pthread_join(threads[i], NULL));
        CHECK(workers[i].port && workers[i].port != port);
        for (unsigned j = 0; j < i; ++j) CHECK(workers[i].port != workers[j].port);
    }

    /* Multiple consumers sleep on one port. Every record must be
     * committed exactly once, including wakeups after a reservation. */
    for (unsigned i = 0; i < ARRAY_LEN(threads); ++i)
        CHECK(!pthread_create(&threads[i], NULL, receive_worker, &workers[i]));
    pthread_barrier_wait(&barrier);
    usleep(30000);
    for (unsigned i = 0; i < ARRAY_LEN(threads); ++i) send_ack(fd, 300 + i);
    unsigned seen = 0;
    for (unsigned i = 0; i < ARRAY_LEN(threads); ++i) {
        CHECK(!pthread_join(threads[i], NULL));
        CHECK(workers[i].seq >= 300 && workers[i].seq <= 303);
        seen |= 1u << (workers[i].seq - 300);
    }
    CHECK(seen == 15 && !pthread_barrier_destroy(&barrier));

    int set = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event event = { .events = EPOLLIN | EPOLLET, .data.u64 = 0x22aa };
    CHECK(set >= 0 && !epoll_ctl(set, EPOLL_CTL_ADD, fd, &event));
    CHECK(!epoll_wait(set, &event, 1, 0));
    workers[0].seq = 401;
    CHECK(!pthread_create(&threads[0], NULL, notify_worker, &workers[0]));
    CHECK(epoll_wait(set, &event, 1, 2000) == 1 && event.data.u64 == 0x22aa && (event.events & EPOLLIN));
    CHECK(!pthread_join(threads[0], NULL));
    union packet reply;
    CHECK(recv(fd, &reply, sizeof reply, MSG_PEEK) > 0);
    CHECK(!epoll_wait(set, &event, 1, 0));
    CHECK(read(fd, &reply, sizeof reply) > 0 && reply.h.nlmsg_seq == 401);
    CHECK(!close(set));
    issue_dump(fd, RTM_GETLINK, AF_UNSPEC, 410);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(name_of(fd, 0).nl_pid == port);
        CHECK(receive_dump(fd, 410, RTM_NEWLINK, 0) >= 1);
        send_ack(fd, 411);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(read(fd, &reply, sizeof reply) > 0 && reply.h.nlmsg_seq == 411);
    struct timeval timeout = { .tv_usec = 20000 };
    CHECK(!setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout));
    FAILS(read(fd, &reply, sizeof reply), EAGAIN);
    CHECK(!close(fd));
    puts("netlink concurrent passed");
    return 0;
}

struct route_request {
    struct nlmsghdr h;
    struct rtmsg route;
    unsigned char attrs[64];
};

static void add_attribute(struct route_request *request, unsigned type, const void *bytes, size_t size) {
    unsigned at = NLMSG_ALIGN(request->h.nlmsg_len);
    CHECK(at + RTA_SPACE(size) <= sizeof(*request));
    struct rtattr *attr = (void *)((unsigned char *)request + at);
    attr->rta_type = type;
    attr->rta_len = RTA_LENGTH(size);
    memcpy(RTA_DATA(attr), bytes, size);
    request->h.nlmsg_len = at + RTA_SPACE(size);
}

static void route_get(int fd, int family, const char *ip, unsigned selected,
        unsigned expected, const char *source, const char *gateway) {
    const size_t size = family == AF_INET ? 4 : 16;
    struct route_request request = {
        .h = { .nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg)), .nlmsg_type = RTM_GETROUTE,
               .nlmsg_flags = NLM_F_REQUEST, .nlmsg_seq = 718 },
        .route = { .rtm_family = family, .rtm_dst_len = size * 8 },
    };
    unsigned char dest[16], src[16], gw[16];
    CHECK(inet_pton(family, ip, dest) == 1);
    add_attribute(&request, RTA_DST, dest, size);
    if (selected) add_attribute(&request, RTA_OIF, &selected, sizeof selected);
    if (!expected) {
        check_error(fd, &request, selected ? ENODEV : ENETUNREACH);
        return;
    }
    CHECK(inet_pton(family, source, src) == 1);
    if (gateway) CHECK(inet_pton(family, gateway, gw) == 1);
    struct iovec vectors[2] = {
        { &request, 1 }, { (char *)&request + 1, request.h.nlmsg_len - 1 },
    };
    CHECK(writev(fd, vectors, 2) == (ssize_t)request.h.nlmsg_len);
    union packet reply;
    vectors[0] = (struct iovec){ &reply, 7 };
    vectors[1] = (struct iovec){ reply.bytes + 7, sizeof reply - 7 };
    int n = readv(fd, vectors, 2);
    CHECK(n >= (int)NLMSG_LENGTH(sizeof(struct rtmsg)) && reply.h.nlmsg_len == (unsigned)n);
    CHECK(reply.h.nlmsg_type == RTM_NEWROUTE && !reply.h.nlmsg_flags && reply.h.nlmsg_seq == 718);
    const struct rtmsg *route = NLMSG_DATA(&reply.h);
    CHECK(route->rtm_family == family && route->rtm_dst_len == size * 8);
    unsigned left = RTM_PAYLOAD(&reply.h), fields = 0;
    for (struct rtattr *attr = RTM_RTA(route); RTA_OK(attr, left); attr = RTA_NEXT(attr, left)) {
        if (attr->rta_type == RTA_OIF) {
            CHECK(RTA_PAYLOAD(attr) == sizeof expected && !memcmp(RTA_DATA(attr), &expected, sizeof expected));
            fields |= 1;
        } else if (attr->rta_type == RTA_DST) {
            CHECK(RTA_PAYLOAD(attr) == size && !memcmp(RTA_DATA(attr), dest, size));
            fields |= 2;
        } else if (attr->rta_type == RTA_PREFSRC) {
            CHECK(RTA_PAYLOAD(attr) == size && !memcmp(RTA_DATA(attr), src, size));
            fields |= 4;
        } else if (attr->rta_type == RTA_GATEWAY) {
            CHECK(gateway && RTA_PAYLOAD(attr) == size && !memcmp(RTA_DATA(attr), gw, size));
            fields |= 8;
        }
    }
    CHECK(!left && fields == (gateway ? 15u : 7u));
}

int test_netlink_routes(void) {
    int fd = open_route(SOCK_RAW);
    struct ifreq link = { .ifr_name = "lo" };
    link.ifr_qlen = 99;
    CHECK(!ioctl(fd, SIOCGIFTXQLEN, &link) && link.ifr_qlen == 0);
    route_get(fd, AF_INET, "127.1.2.3", 0, 2, "127.0.0.1", NULL);
    route_get(fd, AF_INET6, "::1", 2, 2, "::1", NULL);
    route_get(fd, AF_INET, "192.0.2.1", 99, 0, NULL, NULL);
    if (!if_nametoindex("eth0")) {
        route_get(fd, AF_INET, "192.0.2.1", 0, 0, NULL, NULL);
        route_get(fd, AF_INET6, "2001:db8::1", 0, 0, NULL, NULL);
    } else if (if_nametoindex("eth1")) {
        route_get(fd, AF_INET, "10.0.2.2", 0, 1, "10.0.2.15", NULL);
        route_get(fd, AF_INET, "10.42.0.2", 0, 3, "10.42.1.42", NULL);
        route_get(fd, AF_INET, "192.0.2.1", 0, 1, "10.0.2.15", "10.0.2.2");
        route_get(fd, AF_INET, "192.0.2.1", 3, 3, "10.42.1.42", "10.42.0.2");
        route_get(fd, AF_INET6, "fec1::2", 0, 3, "fec1::5054:ff:feca:7e16", NULL);
        route_get(fd, AF_INET6, "fe80::2", 3, 3, "fe80::5054:ff:feca:7e16", NULL);
        route_get(fd, AF_INET6, "2001:db8::1", 0, 1, "fec0::5054:ff:feca:7e15", "fe80::2");
        route_get(fd, AF_INET6, "2001:db8::1", 3, 3, "fec1::5054:ff:feca:7e16", "fe80::2");
        issue_dump(fd, RTM_GETNEIGH, AF_INET6, 719);
        CHECK(receive_dump(fd, 719, RTM_NEWNEIGH, AF_INET6) >= 2);
    }
    CHECK(!close(fd));
    puts("netlink routes passed");
    return 0;
}

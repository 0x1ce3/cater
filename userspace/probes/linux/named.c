/* Local namespace and transport probes shared by the two Linux runtimes.
 * Each test owns its sockets and explicitly unlinks every pathname. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "cmsg_helpers.h"

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "unix line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

struct name {
    struct sockaddr_un addr;
    socklen_t len;
};

#define ADDR(a) ((const struct sockaddr *)&(a).addr), (a).len

static struct name make_name(const char *text) {
    struct name n = { .addr.sun_family = AF_UNIX };
    size_t length = strlen(text);
    CHECK(length && length < sizeof n.addr.sun_path);
    memcpy(n.addr.sun_path, text, length + 1);
    n.len = offsetof(struct sockaddr_un, sun_path) + length + 1;
    if (text[0] == '@') {
        n.addr.sun_path[0] = '\0';
        --n.len;
    }
    return n;
}

static int endpoint(int kind) {
    int fd = socket(AF_UNIX, kind | SOCK_CLOEXEC, 0);
    CHECK(fd >= 0);
    CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC);
    return fd;
}

static void timeout(int fd, int option, long ms) {
    const struct timeval tv = { .tv_sec = ms / 1000, .tv_usec = ms % 1000 * 1000 };
    CHECK(!setsockopt(fd, SOL_SOCKET, option, &tv, sizeof tv));
}

static void option(int fd, int opt, int expected) {
    int value;
    socklen_t len = sizeof value;
    CHECK(!getsockopt(fd, SOL_SOCKET, opt, &value, &len));
    CHECK(len == sizeof value && value == expected);
}

static void credentials(int fd, pid_t peer) {
    struct ucred c;
    socklen_t len = sizeof c;
    CHECK(!getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &c, &len));
    CHECK(len == sizeof c && c.pid == peer && !c.uid && !c.gid);
}

static struct name query(int fd, int peer) {
    struct name n = { .len = sizeof n.addr };
    CHECK(!(peer ? getpeername : getsockname)(fd, (void *)&n.addr, &n.len));
    CHECK(n.addr.sun_family == AF_UNIX && n.len >= 2 && n.len <= sizeof n.addr);
    return n;
}

static void same(struct name a, struct name b) {
    CHECK(a.len == b.len && !memcmp(&a.addr, &b.addr, a.len));
}

static int ready(int fd, short events, short expected) {
    struct pollfd p = { .fd = fd, .events = events };
    int n = poll(&p, 1, 0);
    CHECK(n >= 0);
    return n == (expected != 0) && p.revents == expected;
}

static int listener(struct name addr, int kind, int count) {
    int fd = endpoint(kind);
    CHECK(!bind(fd, ADDR(addr)));
    option(fd, SO_ACCEPTCONN, 0);
    CHECK(!listen(fd, count));
    option(fd, SO_ACCEPTCONN, 1);
    return fd;
}

static void abstract_names(void) {
    struct name a = make_name("@cater");
    struct name b = a;
    b.addr.sun_path[b.len++] = 'z';
    b.len += 2;
    int s = endpoint(SOCK_STREAM), t = endpoint(SOCK_STREAM), u = endpoint(SOCK_DGRAM);
    CHECK(listen(s, 1) < 0 && errno == EINVAL);
    CHECK(bind(s, (const void *)&a.addr, 1) < 0 && errno == EINVAL);
    CHECK(bind(s, (const void *)&a.addr, sizeof a.addr + 1) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_bind, s, 1, a.len) < 0 && errno == EFAULT);
    CHECK(!bind(s, ADDR(a)));
    CHECK(bind(s, ADDR(b)) < 0 && errno == EINVAL);
    CHECK(bind(t, ADDR(a)) < 0 && errno == EADDRINUSE);
    CHECK(!bind(t, ADDR(b)) && !bind(u, ADDR(a)));
    same(query(s, 0), a);
    same(query(t, 0), b);
    same(query(u, 0), a);
    unsigned char prefix[5] = {0};
    socklen_t len = 4;
    CHECK(!getsockname(t, (void *)prefix, &len));
    CHECK(len == b.len && !memcmp(prefix, &b.addr, 4) && prefix[4] == 0);
    len = sizeof prefix;
    CHECK(getpeername(t, (void *)prefix, &len) < 0 && errno == ENOTCONN);
    int alias = dup(s);
    CHECK(alias >= 0 && !close(s));
    s = endpoint(SOCK_STREAM);
    CHECK(bind(s, ADDR(a)) < 0 && errno == EADDRINUSE);
    CHECK(!close(alias) && !bind(s, ADDR(a)));
    CHECK(!close(s) && !close(t) && !close(u));

    for (int i = 0; i < 2; ++i) {
        int fd = endpoint(SOCK_DGRAM);
        struct sockaddr_un automatic = { .sun_family = AF_UNIX };
        CHECK(!bind(fd, (void *)&automatic, 2));
        struct name actual = query(fd, 0);
        CHECK(actual.len == 8 && !actual.addr.sun_path[0]);
        for (int j = 1; j < 6; ++j) CHECK(strchr("0123456789abcdef", actual.addr.sun_path[j]));
        CHECK(!close(fd));
    }
}

static void queues(int kind) {
    struct name server = make_name("@queue"), client = make_name("@requester");
    int s = listener(server, kind | SOCK_NONBLOCK, 1);
    int a = endpoint(kind), b = endpoint(kind | SOCK_NONBLOCK);
    CHECK(!bind(a, ADDR(client)));
    CHECK(ready(s, POLLIN | POLLOUT, 0));
    CHECK(accept(s, NULL, NULL) < 0 && errno == EAGAIN);
    CHECK(!connect(a, ADDR(server)));
    CHECK(connect(a, ADDR(server)) < 0 && errno == EISCONN);
    CHECK(ready(s, POLLIN | POLLOUT, POLLIN));
    CHECK(write(a, "one", 3) == 3);
    CHECK(connect(b, ADDR(server)) < 0 && errno == EAGAIN);
    struct sockaddr_un peer;
    socklen_t len = sizeof peer;
    CHECK(accept4(s, NULL, NULL, O_APPEND) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_accept4, s, 1, &len, 0) < 0 && errno == EFAULT);
    CHECK(ready(s, POLLIN, POLLIN));
    int fillers[64], count = 0;
    while (count < 64 && (fillers[count] = dup(s)) >= 0) ++count;
    CHECK(count < 64 && count > 1 && errno == EMFILE);
    CHECK(accept(s, NULL, NULL) < 0 && errno == EMFILE);
    while (count) CHECK(!close(fillers[--count]));
    len = 4;
    memset(&peer, 0xcc, sizeof peer);
    int child = accept4(s, (void *)&peer, &len, SOCK_NONBLOCK | SOCK_CLOEXEC);
    CHECK(child >= 0 && len == client.len && !memcmp(&peer, &client.addr, 4));
    CHECK(((unsigned char *)&peer)[4] == 0xcc);
    CHECK(fcntl(child, F_GETFL) & O_NONBLOCK);
    CHECK(fcntl(child, F_GETFD) == FD_CLOEXEC);
    same(query(child, 1), client);
    same(query(a, 1), server);
    same(query(child, 0), server);
    credentials(child, getpid());
    credentials(a, getpid());
    char buf[8];
    CHECK(read(child, buf, sizeof buf) == 3 && !memcmp(buf, "one", 3));
    CHECK(read(child, buf, 1) < 0 && errno == EAGAIN);
    CHECK(!connect(b, ADDR(server)));
    len = sizeof peer;
    int other = accept(s, (void *)&peer, &len);
    CHECK(other >= 0 && len == 2 && peer.sun_family == AF_UNIX);
    CHECK(!(fcntl(other, F_GETFL) & O_NONBLOCK) && !fcntl(other, F_GETFD));
    CHECK(!close(s));
    CHECK(write(child, "two", 3) == 3 && !shutdown(child, SHUT_WR));
    CHECK(read(a, buf, sizeof buf) == 3 && !memcmp(buf, "two", 3));
    CHECK(read(a, buf, 1) == 0 && write(a, "!", 1) == 1);
    CHECK(read(child, buf, 1) == 1 && *buf == '!');
    CHECK(!close(child) && !close(a) && !close(b) && !close(other));
}

static void paths(void) {
    struct name path = make_name("/tmp/cater.sock"), moved = make_name("/tmp/cater-moved.sock");
    struct name relative = make_name("cater-moved.sock");
    mode_t mask = umask(0027);
    int s = listener(path, SOCK_STREAM, 3);
    umask(mask);
    struct stat st;
    CHECK(!stat(path.addr.sun_path, &st) && S_ISSOCK(st.st_mode) && (st.st_mode & 0777) == 0750);
    CHECK(open(path.addr.sun_path, O_RDONLY) < 0 && errno == ENXIO);
    int client = endpoint(SOCK_STREAM), same_path = endpoint(SOCK_STREAM);
    CHECK(bind(client, ADDR(path)) < 0 && errno == EADDRINUSE);
    struct name missing = make_name("/tmp/absent-dir/no.sock");
    CHECK(bind(client, ADDR(missing)) < 0 && errno == ENOENT);
    struct name ro = make_name("/etc/fail.sock");
    CHECK(bind(client, ADDR(ro)) < 0 && errno == EROFS);
    int wrong = endpoint(SOCK_DGRAM);
    CHECK(connect(wrong, ADDR(path)) < 0 && errno == EPROTOTYPE);
    CHECK(!close(wrong));
    CHECK(!rename(path.addr.sun_path, moved.addr.sun_path));
    CHECK(connect(client, ADDR(path)) < 0 && errno == ENOENT);
    CHECK(!chdir("/tmp"));
    CHECK(!connect(client, ADDR(relative)));
    CHECK(!chdir("/"));
    same(query(client, 1), path);
    int first = accept(s, NULL, NULL);
    CHECK(first >= 0 && !unlink(moved.addr.sun_path));
    int replacement = listener(moved, SOCK_STREAM, 1);
    CHECK(!connect(same_path, ADDR(moved)));
    int second = accept(replacement, NULL, NULL);
    CHECK(second >= 0 && !close(s) && !close(replacement));
    char c;
    CHECK(write(client, "a", 1) == 1 && write(same_path, "b", 1) == 1);
    CHECK(read(first, &c, 1) == 1 && c == 'a');
    CHECK(read(second, &c, 1) == 1 && c == 'b');
    int stale = endpoint(SOCK_STREAM);
    CHECK(connect(stale, ADDR(moved)) < 0 && errno == ECONNREFUSED);
    CHECK(bind(stale, ADDR(moved)) < 0 && errno == EADDRINUSE);
    CHECK(!unlink(moved.addr.sun_path));
    CHECK(!bind(stale, ADDR(moved)) && !close(stale));
    CHECK(!unlink(moved.addr.sun_path));
    CHECK(!close(client) && !close(same_path) && !close(first) && !close(second));
}

static void wait_limits(void) {
    struct name name = make_name("@limits");
    int s = listener(name, SOCK_STREAM, 1);
    timeout(s, SO_RCVTIMEO, 20);
    CHECK(accept(s, NULL, NULL) < 0 && errno == EAGAIN);
    int a = endpoint(SOCK_STREAM), b = endpoint(SOCK_STREAM);
    CHECK(!connect(a, ADDR(name)));
    timeout(b, SO_SNDTIMEO, 20);
    CHECK(connect(b, ADDR(name)) < 0 && errno == EAGAIN);
    CHECK(!listen(s, 2));
    CHECK(!connect(b, ADDR(name)));
    CHECK(!close(s));
    char c;
    CHECK(!read(a, &c, 1) && !read(b, &c, 1));
    CHECK(!close(a) && !close(b));
}

int test_unix(void) {
    CHECK(socket(AF_UNIX, SOCK_RAW, 0) < 0 && errno == ESOCKTNOSUPPORT);
    CHECK(socket(AF_UNIX, SOCK_STREAM, 1) < 0 && errno == EPROTONOSUPPORT);
    abstract_names();
    queues(SOCK_STREAM);
    queues(SOCK_SEQPACKET);
    paths();
    wait_limits();
    puts("musl unix names passed");
    return 0;
}

static void datagram_flow(void) {
    struct name service = make_name("/tmp/dgram.sock"), client = make_name("@dgram");
    int s = endpoint(SOCK_DGRAM | SOCK_NONBLOCK);
    int c = endpoint(SOCK_DGRAM), d = endpoint(SOCK_DGRAM);
    CHECK(listen(s, 1) < 0 && errno == EOPNOTSUPP);
    CHECK(accept(s, NULL, NULL) < 0 && errno == EOPNOTSUPP);
    CHECK(send(c, "x", 1, 0) < 0 && errno == EDESTADDRREQ);
    CHECK(!bind(s, ADDR(service)) && !bind(c, ADDR(client)));
    CHECK(sendto(c, "hi", 2, 0, ADDR(service)) == 2);
    CHECK(ready(s, POLLIN, POLLIN));
    char buf[8];
    struct name src;
    src.len = sizeof src.addr;
    CHECK(syscall(SYS_recvfrom, s, buf, sizeof buf, 0, 1, &src.len) < 0 && errno == EFAULT);
    src.len = 4;
    memset(&src.addr, 0xff, sizeof src.addr);
    CHECK(recvfrom(s, buf, sizeof buf, MSG_PEEK, (void *)&src.addr, &src.len) == 2);
    CHECK(!memcmp(buf, "hi", 2) && src.len == client.len && !memcmp(&src.addr, &client.addr, 4));
    CHECK(((unsigned char *)&src.addr)[4] == 0xff);
    src.len = sizeof src.addr;
    CHECK(recvfrom(s, buf, sizeof buf, 0, (void *)&src.addr, &src.len) == 2);
    same(src, client);
    CHECK(sendto(s, NULL, 0, 0, ADDR(src)) == 0);
    src.len = sizeof src.addr;
    CHECK(!recvfrom(c, buf, sizeof buf, MSG_DONTWAIT, (void *)&src.addr, &src.len));
    same(src, service);

    CHECK(!connect(c, ADDR(service)));
    same(query(c, 1), service);
    CHECK(!connect(s, ADDR(client)));
    CHECK(sendto(d, "!", 1, 0, ADDR(service)) < 0 && errno == EPERM);
    CHECK(write(c, "ok", 2) == 2 && read(s, buf, sizeof buf) == 2 && !memcmp(buf, "ok", 2));
    struct sockaddr disconnect = { .sa_family = AF_UNSPEC };
    CHECK(!connect(s, &disconnect, sizeof disconnect.sa_family));
    CHECK(sendto(d, "a", 1, 0, ADDR(service)) == 1);
    src.len = sizeof src.addr;
    CHECK(recvfrom(s, buf, sizeof buf, 0, (void *)&src.addr, &src.len) == 1 && !src.len);
    for (int i = 0; i < 8; ++i) CHECK(write(c, "a", 1) == 1);
    CHECK(ready(c, POLLOUT, 0));
    CHECK(send(c, "b", 1, MSG_DONTWAIT) == -1 && errno == EAGAIN);
    CHECK(read(s, buf, sizeof buf) == 1 && ready(c, POLLOUT, POLLOUT));
    CHECK(!close(s) && !unlink(service.addr.sun_path));
    s = endpoint(SOCK_DGRAM | SOCK_NONBLOCK);
    CHECK(!bind(s, ADDR(service)));
    CHECK(send(c, "a", 1, MSG_NOSIGNAL) < 0 && errno == ECONNREFUSED);
    CHECK(read(s, buf, sizeof buf) < 0 && errno == EAGAIN);
    CHECK(!connect(c, ADDR(service)) && write(c, "b", 1) == 1);
    CHECK(read(s, buf, sizeof buf) == 1 && *buf == 'b');
    CHECK(!connect(c, &disconnect, sizeof disconnect.sa_family));
    CHECK(write(c, "!", 1) < 0 && errno == EDESTADDRREQ);
    CHECK(!close(s) && !close(c) && !close(d) && !unlink(service.addr.sun_path));
}

static void datagram_batches(void) {
    struct name name = make_name("@batch");
    int s = endpoint(SOCK_DGRAM), c = endpoint(SOCK_DGRAM);
    const int one = 1;
    CHECK(!setsockopt(c, SOL_SOCKET, SO_PASSCRED, &one, sizeof one));
    CHECK(!bind(s, ADDR(name)));
    char buf[2][4] = {"a", "bcd"};
    struct iovec io[2] = {{buf[0], 1}, {buf[1], 3}};
    struct mmsghdr batch[2] = {0};
    for (int i = 0; i < 2; ++i) {
        batch[i].msg_hdr.msg_name = &name.addr;
        batch[i].msg_hdr.msg_namelen = name.len;
        batch[i].msg_hdr.msg_iov = &io[i];
        batch[i].msg_hdr.msg_iovlen = 1;
    }
    CHECK(sendmmsg(c, batch, 2, 0) == 2);
    CHECK(batch[0].msg_len == 1 && batch[1].msg_len == 3);
    struct name sender = query(c, 0);
    CHECK(sender.len == 8 && !sender.addr.sun_path[0]);
    struct sockaddr_un sources[2];
    memset(buf, 0, sizeof buf);
    for (int i = 0; i < 2; ++i) {
        batch[i].msg_hdr.msg_name = &sources[i];
        batch[i].msg_hdr.msg_namelen = sizeof sources[i];
        io[i].iov_len = 1;
    }
    CHECK(recvmmsg(s, batch, 2, MSG_TRUNC | MSG_DONTWAIT, NULL) == 2);
    CHECK(batch[0].msg_len == 1 && batch[1].msg_len == 3);
    CHECK(batch[1].msg_hdr.msg_flags == MSG_TRUNC && buf[0][0] == 'a' && buf[1][0] == 'b');
    for (int i = 0; i < 2; ++i) {
        CHECK(batch[i].msg_hdr.msg_namelen == sender.len);
        CHECK(!memcmp(&sources[i], &sender.addr, sender.len));
    }
    CHECK(!close(c) && !close(s));
}

int test_unix_dgram(void) {
    datagram_flow();
    datagram_batches();
    puts("musl unix datagrams passed");
    return 0;
}

union control {
    struct cmsghdr header;
    unsigned char bytes[CMSG_SPACE(sizeof(struct ucred)) + CMSG_SPACE(sizeof(int))];
};

static ssize_t send_file(int fd, int file, struct name *to) {
    char c = 'f';
    struct iovec iov = {&c, 1};
    union control data = {0};
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = &data,
        .msg_controllen = CMSG_SPACE(sizeof(int)) };
    if (to) {
        msg.msg_name = &to->addr;
        msg.msg_namelen = to->len;
    }
    data.header.cmsg_level = SOL_SOCKET;
    data.header.cmsg_type = SCM_RIGHTS;
    data.header.cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(&data.header), &file, sizeof file);
    return sendmsg(fd, &msg, MSG_NOSIGNAL);
}

static void read_file(int fd, pid_t sender, struct name *source) {
    union control data = {0};
    char c;
    struct iovec iov = {&c, 1};
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = &data,
        .msg_controllen = sizeof data };
    if (source) {
        msg.msg_name = &source->addr;
        msg.msg_namelen = sizeof source->addr;
    }
    CHECK(recvmsg(fd, &msg, MSG_CMSG_CLOEXEC) == 1 && c == 'f');
    if (source) source->len = msg.msg_namelen;
    CHECK(!(msg.msg_flags & (MSG_CTRUNC | MSG_TRUNC)));
    struct cmsghdr *item = CMSG_FIRSTHDR(&msg);
    CHECK(item && item->cmsg_level == SOL_SOCKET && item->cmsg_type == SCM_CREDENTIALS);
    struct ucred who;
    CHECK(item->cmsg_len == CMSG_LEN(sizeof who));
    memcpy(&who, CMSG_DATA(item), sizeof who);
    CHECK(who.pid == sender && !who.uid && !who.gid);
    item = next_header(&msg, item);
    CHECK(item && item->cmsg_level == SOL_SOCKET && item->cmsg_type == SCM_RIGHTS);
    int file;
    CHECK(item->cmsg_len == CMSG_LEN(sizeof file));
    memcpy(&file, CMSG_DATA(item), sizeof file);
    CHECK(fcntl(file, F_GETFD) == FD_CLOEXEC);
    static const char greeting[] = "Welcome to Cater!\n";
    char buf[sizeof greeting - 1];
    CHECK(read(file, buf, sizeof buf) == sizeof buf && !memcmp(buf, greeting, sizeof buf));
    CHECK(!close(file));
}

static void enable_credentials(int fd) {
    int one = 1;
    CHECK(!setsockopt(fd, SOL_SOCKET, SO_PASSCRED, &one, sizeof one));
}

int unix_client(const char *closed_fd) {
    CHECK(fcntl(atoi(closed_fd), F_GETFD) < 0 && errno == EBADF);
    struct name service = make_name("@exec-service");
    int c = endpoint(SOCK_SEQPACKET);
    enable_credentials(c);
    CHECK(!connect(c, ADDR(service)));
    credentials(c, getppid());
    CHECK(query(c, 0).len == 8);
    int file = open("/etc/motd", O_RDONLY | O_CLOEXEC);
    CHECK(file >= 0 && send_file(c, file, NULL) == 1);
    CHECK(!close(file));
    timeout(c, SO_RCVTIMEO, 3000);
    char response;
    CHECK(read(c, &response, 1) == 1 && response == 'Y');
    CHECK(!close(c));
    return 0;
}

static void exec_connect(const char *image) {
    struct name name = make_name("@exec-service");
    int s = listener(name, SOCK_SEQPACKET, 2);
    enable_credentials(s);
    timeout(s, SO_RCVTIMEO, 3000);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        char number[16];
        snprintf(number, sizeof number, "%d", s);
        char *argv[] = {(char *)image, "--unix-client", number, NULL};
        char *env[] = {"PATH=/bin", NULL};
        execve(image, argv, env);
        _exit(125);
    }
    struct pollfd p = { .fd = s, .events = POLLIN };
    CHECK(poll(&p, 1, 3000) == 1 && p.revents == POLLIN);
    int child = accept4(s, NULL, NULL, SOCK_CLOEXEC);
    CHECK(child >= 0);
    CHECK(!close(s));
    credentials(child, pid);
    option(child, SO_PASSCRED, 1);
    struct name peer = query(child, 1);
    CHECK(peer.len == 8 && !peer.addr.sun_path[0]);
    read_file(child, pid, NULL);
    CHECK(write(child, "Y", 1) == 1 && !close(child));
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
}

static void queued_rights(void) {
    struct name service = make_name("@queued-rights");
    for (int i = 0; i < 12; ++i) {
        int s = listener(service, SOCK_SEQPACKET, 2);
        int a = endpoint(SOCK_SEQPACKET), b = endpoint(SOCK_SEQPACKET);
        int p[2];
        CHECK(!pipe2(p, O_NONBLOCK));
        CHECK(!connect(a, ADDR(service)) && !connect(b, ADDR(service)));
        CHECK(send_file(a, s, NULL) < 0 && errno == ELOOP);
        CHECK(send_file(a, p[1], NULL) == 1 && send_file(b, p[1], NULL) == 1);
        CHECK(!close(p[1]));
        char c;
        CHECK(read(p[0], &c, 1) < 0 && errno == EAGAIN);
        if (i & 1) {
            CHECK(!shutdown(s, SHUT_RD));
            CHECK(accept(s, NULL, NULL) < 0 && errno == EINVAL);
            CHECK(!read(p[0], &c, 1));
        }
        CHECK(!close(s));
        CHECK(!read(p[0], &c, 1));
        CHECK(!close(p[0]) && !close(a) && !close(b));
    }
    struct name target = make_name("@dgram-rights"), sender = make_name("@dgram-source"), source;
    int s = endpoint(SOCK_DGRAM), c = endpoint(SOCK_DGRAM);
    enable_credentials(s);
    CHECK(!bind(s, ADDR(target)) && !bind(c, ADDR(sender)));
    int file = open("/etc/motd", O_RDONLY);
    CHECK(file >= 0 && send_file(c, file, &target) == 1);
    CHECK(!close(c) && !close(file));
    read_file(s, getpid(), &source);
    same(source, sender);
    CHECK(!close(s));
}

enum { workers = 4, rounds = 12 };

static void *requests(void *arg) {
    struct name service = make_name("@parallel");
    const unsigned id = (unsigned)(uintptr_t)arg;
    for (unsigned i = 0; i < rounds; ++i) {
        int c = endpoint(SOCK_STREAM);
        timeout(c, SO_SNDTIMEO, 3000);
        timeout(c, SO_RCVTIMEO, 3000);
        CHECK(!connect(c, ADDR(service)));
        unsigned char n = (unsigned char)(id * rounds + i);
        CHECK(write(c, &n, 1) == 1 && !shutdown(c, SHUT_WR));
        unsigned char reply;
        CHECK(read(c, &reply, 1) == 1 && reply == n + 1);
        CHECK(!close(c));
    }
    return NULL;
}

static void parallel_connect(void) {
    struct name name = make_name("@parallel");
    int fd = listener(name, SOCK_STREAM, 1);
    timeout(fd, SO_RCVTIMEO, 3000);
    pthread_t threads[workers];
    unsigned char seen[workers * rounds] = {0};
    for (uintptr_t i = 0; i < workers; ++i)
        CHECK(!pthread_create(threads + i, NULL, requests, (void *)i));
    for (int i = 0; i < workers * rounds; ++i) {
        int child = accept(fd, NULL, NULL);
        CHECK(child >= 0);
        unsigned char n;
        CHECK(read(child, &n, 1) == 1 && n < sizeof seen && !seen[n]);
        seen[n] = 1;
        CHECK(!read(child, &n, 1));
        ++n;
        CHECK(write(child, &n, 1) == 1 && !close(child));
    }
    for (int i = 0; i < workers; ++i) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!close(fd));
}

int test_unix_life(const char *image) {
    exec_connect(image);
    queued_rights();
    parallel_connect();
    puts("musl unix lifetime passed");
    return 0;
}
